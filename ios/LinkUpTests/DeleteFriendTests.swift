import Foundation
import XCTest
@testable import LinkUp

/// LOW-3: remove (delete) friends.
@MainActor
final class DeleteFriendTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var dedupURL: URL!
    private var historyURL: URL!

    private let idMe = Data(hexString: "c3c3c3c3c3c3c3c3")!
    private let idA = Data(hexString: "a1a1a1a1a1a1a1a1")!
    private let idB = Data(hexString: "b2b2b2b2b2b2b2b2")!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "org.linkup.tests.deletefriend.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        // Fixed own user_id so restarted AppState instances share the same identity.
        defaults.set(idMe, forKey: "linkup.ownUserId.v1")
        defaults.set("Me", forKey: "linkup.displayName.v1")
        let tmp = FileManager.default.temporaryDirectory
        dedupURL = tmp.appendingPathComponent("linkup-delfriend-dedup-\(UUID().uuidString).json")
        historyURL = tmp.appendingPathComponent("linkup-delfriend-history-\(UUID().uuidString).json")
        defaults.set(try JSONEncoder().encode([alex, bella]), forKey: "linkup.pairedFriends.v1")
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dedupURL)
        try? FileManager.default.removeItem(at: historyURL)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makeAppState() -> AppState {
        AppState(userDefaults: defaults, dedupStorageURL: dedupURL, messageHistoryStorageURL: historyURL)
    }

    /// Simulates an app restart: flushes the dedup set to disk and builds a fresh AppState.
    private func restart(_ appState: AppState) -> AppState {
        appState.relayEngine.flushDedupPersistence()
        // BUGHUNT-1 F5: history persistence is off the main actor now, so a restart has to drain it first.
        appState.flushHistoryPersistence()
        return makeAppState()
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

    private var alex: PairedFriend {
        PairedFriend(id: idA, displayName: "Alex", pairedAt: Date(timeIntervalSince1970: 1_797_064_810))
    }

    private var bella: PairedFriend {
        PairedFriend(id: idB, displayName: "Bella", pairedAt: Date(timeIntervalSince1970: 1_797_064_800))
    }

    private func seedConversations(_ appState: AppState) throws {
        XCTAssertEqual(Set(appState.pairedFriends.map(\.id)), [idA, idB])
        XCTAssertTrue(appState.sendMessage(to: alex, text: "To Alex"))
        appState.handleIncomingRawFrame(try incomingWire(from: idA, msgId: "1111111111111111", text: "From Alex"))
        XCTAssertTrue(appState.sendMessage(to: bella, text: "To Bella"))
        XCTAssertEqual(appState.messages(for: alex).count, 2)
    }

    // MARK: - Tests

    func testRemoveFriendAndDeleteMessages() throws {
        let appState = makeAppState()
        try seedConversations(appState)

        XCTAssertTrue(appState.removeFriend(idA, deleteMessages: true))
        XCTAssertFalse(appState.isPaired(idA))
        XCTAssertEqual(appState.pairedFriends.map(\.id), [idB])
        XCTAssertEqual(appState.sortedPairedFriends.map(\.id), [idB])
        XCTAssertTrue(appState.messages(for: alex).isEmpty)
        XCTAssertNil(appState.lastInteractionSequence[idA])
        XCTAssertEqual(appState.messages(for: bella).map(\.text), ["To Bella"], "Other friends untouched")

        XCTAssertFalse(appState.removeFriend(idA, deleteMessages: true), "Removing twice is a no-op")
    }

    func testRemoveFriendKeepMessages() throws {
        let appState = makeAppState()
        try seedConversations(appState)

        XCTAssertTrue(appState.removeFriend(idA, deleteMessages: false))
        XCTAssertFalse(appState.isPaired(idA))
        XCTAssertEqual(appState.sortedPairedFriends.map(\.id), [idB])
        XCTAssertNil(appState.lastInteractionSequence[idA], "Per-friend sort state is cleared")
        XCTAssertEqual(appState.messages(for: alex).map(\.text), ["To Alex", "From Alex"])

        let restarted = restart(appState)
        XCTAssertFalse(restarted.isPaired(idA))
        XCTAssertEqual(restarted.messages(for: alex).map(\.text), ["To Alex", "From Alex"])
        XCTAssertNil(restarted.lastInteractionSequence[idA])
    }

    func testRemovalPersistsAcrossRestart() throws {
        var appState = makeAppState()
        try seedConversations(appState)
        appState.removeFriend(idA, deleteMessages: true)

        appState = restart(appState)
        XCTAssertFalse(appState.isPaired(idA), "Removed friend must stay gone after reload")
        XCTAssertEqual(appState.pairedFriends.map(\.id), [idB])
        XCTAssertTrue(appState.messages(for: alex).isEmpty)
        XCTAssertEqual(appState.messages(for: bella).map(\.text), ["To Bella"])
    }

    func testDedupSetIntactAfterRemoveAndRestart() throws {
        var appState = makeAppState()
        let oldWire = try incomingWire(from: idA, msgId: "3333333333333333", text: "Old message")
        appState.handleIncomingRawFrame(oldWire)
        XCTAssertEqual(appState.messages(for: alex).count, 1)

        appState.removeFriend(idA, deleteMessages: true)
        appState.handleIncomingRawFrame(oldWire)
        XCTAssertTrue(appState.messages.isEmpty, "Old msg_id must stay rejected after removal")

        appState = restart(appState)
        appState.handleIncomingRawFrame(oldWire)
        XCTAssertTrue(appState.messages.isEmpty, "Old msg_id must stay rejected after removal + restart")

        // Even after re-adding the friend, the old msg_id is still deduplicated.
        // (AUDIT-3: v1 QR pairing is refused, so re-add through the in-memory friend list.)
        appState.pairedFriends.append(alex)
        appState.handleIncomingRawFrame(oldWire)
        XCTAssertTrue(appState.messages(for: alex).isEmpty)
    }

    func testFramesFromRemovedUserDoNotCreateFriendConversation() throws {
        let appState = makeAppState()
        try seedConversations(appState)
        appState.removeFriend(idA, deleteMessages: true)

        appState.handleIncomingRawFrame(try incomingWire(from: idA, msgId: "4444444444444444", text: "Still there?"))
        XCTAssertFalse(appState.isPaired(idA))
        XCTAssertEqual(appState.pairedFriends.map(\.id), [idB])
        XCTAssertEqual(appState.sortedPairedFriends.map(\.id), [idB], "No friend conversation for a removed user")
    }

    func testReAddViaPersistedFriendStoreWorks() throws {
        var appState = makeAppState()
        try seedConversations(appState)
        appState.removeFriend(idA, deleteMessages: true)
        appState = restart(appState)

        // AUDIT-3: v1 QR re-add is refused; a returned friend is restored through the
        // persisted paired-friends store (as a v2 pairing would after confirmation).
        let readded = PairedFriend(id: idA, displayName: "Alex Again", pairedAt: Date())
        defaults.set(try JSONEncoder().encode([readded, bella]), forKey: "linkup.pairedFriends.v1")
        appState = makeAppState()

        XCTAssertTrue(appState.isPaired(idA))
        XCTAssertEqual(Set(appState.pairedFriends.map(\.id)), [idA, idB])
        let friend = try XCTUnwrap(appState.pairedFriends.first { $0.id == idA })

        XCTAssertTrue(appState.sendMessage(to: friend, text: "Welcome back"))
        appState.handleIncomingRawFrame(try incomingWire(from: idA, msgId: "5555555555555555", text: "Thanks!"))
        XCTAssertEqual(appState.messages(for: friend).map(\.text), ["Welcome back", "Thanks!"])
        XCTAssertEqual(appState.sortedPairedFriends.first?.id, idA)

        appState = restart(appState)
        XCTAssertTrue(appState.isPaired(idA), "Re-added friend persists")
        XCTAssertEqual(appState.pairedFriends.first { $0.id == idA }?.displayName, "Alex Again")
    }

    // MARK: - Open chat closes on removal (navigation path)

    func testRemovingFriendPrunesOpenChatFromNavigationPath() {
        let appState = makeAppState()
        var path = [idA]
        appState.removeFriend(idA, deleteMessages: false)
        path = MessagesView.prunedPath(path, pairedIds: appState.pairedFriends.map(\.id))
        XCTAssertEqual(path, [], "Chat with the removed friend is popped")
    }

    func testPrunedPathKeepsStillPairedChatsInOrder() {
        XCTAssertEqual(MessagesView.prunedPath([idB, idA], pairedIds: [idA, idB]), [idB, idA])
        XCTAssertEqual(MessagesView.prunedPath([idB, idA], pairedIds: [idB]), [idB])
        XCTAssertEqual(MessagesView.prunedPath([], pairedIds: [idA]), [])
    }
}
