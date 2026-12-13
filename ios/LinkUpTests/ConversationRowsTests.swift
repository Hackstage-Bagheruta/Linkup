import Foundation
import XCTest
@testable import LinkUp

/// BUG bed618ec: "Delete conversation" must visibly remove the row while the friend stays paired.
@MainActor
final class ConversationRowsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var dedupURL: URL!
    private var historyURL: URL!

    private let idMe = Data(hexString: "c3c3c3c3c3c3c3c3")!
    private let idA = Data(hexString: "a1a1a1a1a1a1a1a1")!
    private let idB = Data(hexString: "b2b2b2b2b2b2b2b2")!
    private let idC = Data(hexString: "d4d4d4d4d4d4d4d4")!

    private var alex: PairedFriend {
        PairedFriend(id: idA, displayName: "Alex", pairedAt: Date(timeIntervalSince1970: 1_797_064_810))
    }

    private var bella: PairedFriend {
        PairedFriend(id: idB, displayName: "Bella", pairedAt: Date(timeIntervalSince1970: 1_797_064_800))
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "org.linkup.tests.conversationrows.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(idMe, forKey: "linkup.ownUserId.v1")
        defaults.set("Me", forKey: "linkup.displayName.v1")
        let tmp = FileManager.default.temporaryDirectory
        dedupURL = tmp.appendingPathComponent("linkup-rows-dedup-\(UUID().uuidString).json")
        historyURL = tmp.appendingPathComponent("linkup-rows-history-\(UUID().uuidString).json")
        defaults.set(try JSONEncoder().encode([alex, bella]), forKey: "linkup.pairedFriends.v1")
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dedupURL)
        try? FileManager.default.removeItem(at: historyURL)
        try super.tearDownWithError()
    }

    private func makeAppState() -> AppState {
        AppState(userDefaults: defaults, dedupStorageURL: dedupURL, messageHistoryStorageURL: historyURL)
    }

    private func incomingWire(from src: Data, msgId: String, text: String) throws -> Data {
        let frame = LinkUpFrame(
            type: .msg,
            flags: [],
            hopCount: 0,
            maxHops: 2,
            msgId: try XCTUnwrap(Data(hexString: msgId)),
            createdAt: UInt32(Date().timeIntervalSince1970),
            ttlSec: 3600,
            srcId: src,
            dstId: idMe,
            hopTrace: [],
            payload: Data(text.utf8),
            signature: nil
        )
        return try frame.encode()
    }

    func testFriendsWithoutMessagesAreNotConversationRows() {
        let appState = makeAppState()
        XCTAssertTrue(appState.conversationRows.isEmpty)
        XCTAssertEqual(Set(appState.friendsWithoutConversation.map(\.id)), [idA, idB])

        XCTAssertTrue(appState.sendMessage(to: bella, text: "Hi Bella"))
        XCTAssertEqual(appState.conversationRows.map(\.id), [idB])
        XCTAssertEqual(appState.friendsWithoutConversation.map(\.id), [idA])
    }

    func testDeleteConversationRemovesRowButKeepsFriendPaired() throws {
        let appState = makeAppState()
        XCTAssertTrue(appState.sendMessage(to: alex, text: "To Alex"))
        appState.handleIncomingRawFrame(try incomingWire(from: idA, msgId: "1111111111111111", text: "From Alex"))
        appState.handleIncomingRawFrame(try incomingWire(from: idB, msgId: "2222222222222222", text: "From Bella"))
        XCTAssertEqual(Set(appState.conversationRows.map(\.id)), [idA, idB])

        appState.deleteConversation(with: idA)

        XCTAssertEqual(appState.conversationRows.map(\.id), [idB], "Deleted conversation must leave the list")
        XCTAssertTrue(appState.isPaired(idA), "Friend stays paired after deleting the conversation")
        XCTAssertEqual(appState.pairedFriends.count, 2)
        XCTAssertEqual(appState.friendsWithoutConversation.map(\.id), [idA], "Friend is listed under Friends")

        // Messaging again brings the conversation row back.
        XCTAssertTrue(appState.sendMessage(to: alex, text: "Hi again"))
        XCTAssertEqual(appState.conversationRows.first?.id, idA)
        XCTAssertTrue(appState.friendsWithoutConversation.isEmpty)
    }

    func testSplitPreservesOrderAndIgnoresUnpairedSenders() {
        let carol = PairedFriend(id: idC, displayName: "Carol", pairedAt: Date(timeIntervalSince1970: 1_797_064_820))
        let stranger = Data(hexString: "eeeeeeeeeeeeeeee")!
        let messages = [
            ChatMessage(id: Data(repeating: 1, count: 8), senderId: idMe, recipientId: idC, text: "c",
                        createdAt: Date(timeIntervalSince1970: 10), hopTrace: [], isOutgoing: true,
                        delivered: false, receiptTrace: nil),
            ChatMessage(id: Data(repeating: 2, count: 8), senderId: idA, recipientId: idMe, text: "a",
                        createdAt: Date(timeIntervalSince1970: 20), hopTrace: [], isOutgoing: false,
                        delivered: true, receiptTrace: nil),
            ChatMessage(id: Data(repeating: 3, count: 8), senderId: stranger, recipientId: idMe, text: "x",
                        createdAt: Date(timeIntervalSince1970: 30), hopTrace: [], isOutgoing: false,
                        delivered: true, receiptTrace: nil),
        ]
        let split = ConversationList.split(sortedFriends: [alex, bella, carol], messages: messages)
        XCTAssertEqual(split.conversations.map(\.id), [idA, idC])
        XCTAssertEqual(split.friendsWithoutMessages.map(\.id), [idB])
    }
}
