import Foundation
import XCTest
@testable import LinkUp

/// LOW-7: delete conversations (Android parity with `DeleteConversationTest.kt`).
@MainActor
final class DeleteConversationTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var dedupURL: URL!
    private var historyURL: URL!

    private let idMe = Data(hexString: "c3c3c3c3c3c3c3c3")!
    private let idA = Data(hexString: "a1a1a1a1a1a1a1a1")!
    private let idB = Data(hexString: "b2b2b2b2b2b2b2b2")!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "org.linkup.tests.deleteconversation.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        // Fixed own user_id so restarted AppState instances share the same identity.
        defaults.set(idMe, forKey: "linkup.ownUserId.v1")
        defaults.set("Me", forKey: "linkup.displayName.v1")
        let tmp = FileManager.default.temporaryDirectory
        dedupURL = tmp.appendingPathComponent("linkup-del-dedup-\(UUID().uuidString).json")
        historyURL = tmp.appendingPathComponent("linkup-del-history-\(UUID().uuidString).json")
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

    /// Persists Alex & Bella as paired friends (same storage AppState uses for QR pairing).
    private func pairFriends(_ appState: AppState) -> (PairedFriend, PairedFriend) {
        XCTAssertEqual(Set(appState.pairedFriends.map(\.id)), [idA, idB])
        return (alex, bella)
    }

    // MARK: - Tests

    func testHistoryPersistsAcrossRestart() throws {
        var appState = makeAppState()
        let (alex, _) = pairFriends(appState)
        XCTAssertTrue(appState.sendMessage(to: alex, text: "Hi Alex"))
        appState.handleIncomingRawFrame(try incomingWire(from: idA, msgId: "1111111111111111", text: "Hey!"))
        XCTAssertEqual(appState.messages(for: alex).count, 2)

        appState = restart(appState)
        XCTAssertEqual(appState.messages(for: alex).map(\.text), ["Hi Alex", "Hey!"])
    }

    func testDeleteConversationClearsOnlyThatPeerAndPersistsAcrossRestart() throws {
        var appState = makeAppState()
        let (alex, bella) = pairFriends(appState)
        XCTAssertTrue(appState.sendMessage(to: alex, text: "To Alex"))
        appState.handleIncomingRawFrame(try incomingWire(from: idA, msgId: "1111111111111111", text: "From Alex"))
        XCTAssertTrue(appState.sendMessage(to: bella, text: "To Bella"))
        appState.handleIncomingRawFrame(try incomingWire(from: idB, msgId: "2222222222222222", text: "From Bella"))

        XCTAssertEqual(appState.deleteConversation(with: idA), 2)
        XCTAssertTrue(appState.messages(for: alex).isEmpty)
        XCTAssertEqual(appState.messages(for: bella).map(\.text), ["To Bella", "From Bella"])

        appState = restart(appState)
        XCTAssertTrue(appState.messages(for: alex).isEmpty, "Deleted conversation must stay deleted after restart")
        XCTAssertEqual(appState.messages(for: bella).map(\.text), ["To Bella", "From Bella"])
    }

    func testDeleteConversationKeepsFriendAndDropsItBelowActiveChats() throws {
        var appState = makeAppState()
        let (alex, bella) = pairFriends(appState)
        XCTAssertTrue(appState.sendMessage(to: bella, text: "To Bella"))
        XCTAssertTrue(appState.sendMessage(to: alex, text: "To Alex"))
        XCTAssertEqual(appState.sortedPairedFriends.map(\.id), [idA, idB])

        appState.deleteConversation(with: idA)
        XCTAssertTrue(appState.isPaired(idA), "Friendship must survive conversation deletion")
        XCTAssertEqual(appState.pairedFriends.count, 2)
        XCTAssertEqual(appState.sortedPairedFriends.map(\.id), [idB, idA])

        appState = restart(appState)
        XCTAssertTrue(appState.isPaired(idA))
        XCTAssertEqual(appState.sortedPairedFriends.map(\.id), [idB, idA])
    }

    func testDedupSetIntactAfterDeleteAndRestart() throws {
        var appState = makeAppState()
        let (alex, _) = pairFriends(appState)
        let oldWire = try incomingWire(from: idA, msgId: "3333333333333333", text: "Old message")
        appState.handleIncomingRawFrame(oldWire)
        XCTAssertEqual(appState.messages(for: alex).count, 1)

        appState.deleteConversation(with: idA)
        // Same session: re-received old msg_id is dropped by the dedup set.
        appState.handleIncomingRawFrame(oldWire)
        XCTAssertTrue(appState.messages(for: alex).isEmpty, "Old msg_id must not reappear after deletion")

        // After restart: persisted dedup set still rejects the old msg_id.
        appState = restart(appState)
        appState.handleIncomingRawFrame(oldWire)
        XCTAssertTrue(appState.messages(for: alex).isEmpty, "Old msg_id must not reappear after restart")

        // A genuinely new message starts a fresh chat.
        appState.handleIncomingRawFrame(try incomingWire(from: idA, msgId: "4444444444444444", text: "New message"))
        XCTAssertEqual(appState.messages(for: alex).map(\.text), ["New message"])
        XCTAssertEqual(appState.sortedPairedFriends.first?.id, idA)
    }

    func testDeleteAllConversationsKeepsFriendsAndPersists() throws {
        var appState = makeAppState()
        let (alex, bella) = pairFriends(appState)
        XCTAssertTrue(appState.sendMessage(to: alex, text: "To Alex"))
        appState.handleIncomingRawFrame(try incomingWire(from: idB, msgId: "5555555555555555", text: "From Bella"))

        XCTAssertEqual(appState.deleteAllConversations(), 2)
        XCTAssertTrue(appState.messages.isEmpty)
        XCTAssertEqual(Set(appState.pairedFriends.map(\.id)), [idA, idB])

        appState = restart(appState)
        XCTAssertTrue(appState.messages.isEmpty)
        XCTAssertTrue(appState.messages(for: alex).isEmpty)
        XCTAssertTrue(appState.messages(for: bella).isEmpty)
        XCTAssertEqual(Set(appState.pairedFriends.map(\.id)), [idA, idB])
        // No messages left -> pairedAt descending ordering (Alex paired later).
        XCTAssertEqual(appState.sortedPairedFriends.map(\.id), [idA, idB])
    }
}
