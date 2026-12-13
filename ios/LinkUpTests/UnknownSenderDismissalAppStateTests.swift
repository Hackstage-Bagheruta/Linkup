import Foundation
import XCTest
@testable import LinkUp

/// STUCK-UNKNOWN-SENDER (b7636b55): the wiring half — `removeFriend` while a message is still in the relay
/// path, the frame then arriving through the real receive path, and dismissing the resulting unknown-sender
/// conversation so it is gone after a relaunch.
///
/// This needs the app module (`AppState`), so it runs only under Xcode on a Mac. The same semantics are pinned
/// without the app module by `UnknownSenderDismissalTests` (pure, also runnable on Linux) and, on Android, by
/// `UnknownSenderDismissalTest`.
@MainActor
final class UnknownSenderDismissalAppStateTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var dedupURL: URL!
    private var historyURL: URL!

    private let idMe = Data(hexString: "c3c3c3c3c3c3c3c3")!
    private let idA = Data(hexString: "a1a1a1a1a1a1a1a1")!
    private let idB = Data(hexString: "b2b2b2b2b2b2b2b2")!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "org.linkup.tests.stuckunknown.\\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(idMe, forKey: "linkup.ownUserId.v1")
        defaults.set("Me", forKey: "linkup.displayName.v1")
        let tmp = FileManager.default.temporaryDirectory
        dedupURL = tmp.appendingPathComponent("linkup-stuck-dedup-\\(UUID().uuidString).json")
        historyURL = tmp.appendingPathComponent("linkup-stuck-history-\\(UUID().uuidString).json")
        defaults.set(try JSONEncoder().encode([alex]), forKey: "linkup.pairedFriends.v1")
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

    private func restart(_ appState: AppState) -> AppState {
        appState.relayEngine.flushDedupPersistence()
        return makeAppState()
    }

    private var alex: PairedFriend {
        PairedFriend(id: idA, displayName: "Alex", pairedAt: Date(timeIntervalSince1970: 1_797_064_810))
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

    /// B re-adds A: the same persisted paired-friends key `removeFriend` wrote.
    private func rePair(_ friend: PairedFriend) throws {
        defaults.set(try JSONEncoder().encode([friend]), forKey: "linkup.pairedFriends.v1")
    }

    // MARK: - The human lead's repro, end to end through the real receive path

    func testMessageInFlightAcrossRemovalLandsInDismissibleUnknownBucket() throws {
        var appState = makeAppState()
        XCTAssertTrue(appState.isPaired(idA))

        // A's message is already on its way when B removes A, deleting messages (the reported repro).
        let inFlight = try incomingWire(from: idA, msgId: "7777777777777777", text: "sent before you removed me")
        XCTAssertTrue(appState.removeFriend(idA, deleteMessages: true))
        XCTAssertFalse(appState.isPaired(idA))
        XCTAssertTrue(appState.unknownSenders.isEmpty, "nothing stored yet")

        // The frame arrives after the removal: it is delivered (F-02, never silently dropped) into the
        // unknown bucket instead of sitting in a state the UI cannot clear.
        appState.handleIncomingRawFrame(inFlight)
        XCTAssertEqual(appState.unknownSenders.map(\.id), [idA])
        XCTAssertEqual(appState.unknownSenders.first?.lastText, "sent before you removed me")
        XCTAssertTrue(appState.conversationRows.isEmpty, "a removed friend has no paired conversation row")

        // The row exposes a dismissal, and dismissing deletes that sender's stored text.
        let target = ConversationDismissTarget.unknownSender(
            id: idA,
            displayName: appState.resolveDisplayName(for: idA)
        )
        XCTAssertTrue(target.isUnknownSender)
        XCTAssertEqual(appState.dismissUnknownSender(target.id), 1)
        XCTAssertTrue(appState.unknownSenders.isEmpty)
        XCTAssertTrue(appState.messages.isEmpty)

        // ... and it stays gone after a relaunch.
        appState = restart(appState)
        XCTAssertTrue(appState.unknownSenders.isEmpty, "dismissal must survive relaunch")
        XCTAssertTrue(appState.messages.isEmpty, "the sender's text must be gone from disk")
    }

    /// POLICY: dismissal deletes, it does not block. A plain MSG is unsigned, so `src_id` is an unauthenticated
    /// claim and a permanent per-id block could censor a third party. A later message re-appears and is again
    /// dismissible.
    func testDismissalDoesNotSilentlyBlockLaterMessagesFromTheSameId() throws {
        var appState = makeAppState()
        XCTAssertTrue(appState.removeFriend(idA, deleteMessages: true))

        appState.handleIncomingRawFrame(try incomingWire(from: idA, msgId: "8888888888888888", text: "first"))
        XCTAssertEqual(appState.unknownSenders.map(\.id), [idA])
        XCTAssertEqual(appState.dismissUnknownSender(idA), 1)
        XCTAssertTrue(appState.unknownSenders.isEmpty)

        // A genuinely new msg_id from the same claimed id: visible again, never silently dropped.
        appState.handleIncomingRawFrame(try incomingWire(from: idA, msgId: "9999999999999999", text: "again"))
        XCTAssertEqual(appState.unknownSenders.map(\.id), [idA])
        XCTAssertEqual(appState.unknownSenders.first?.lastText, "again")
        // ... and clearable again.
        XCTAssertEqual(appState.dismissUnknownSender(idA), 1)
        XCTAssertTrue(appState.unknownSenders.isEmpty)
    }

    /// Re-pairing must not produce a ghost duplicate of the dismissed conversation.
    func testRePairingAfterDismissalShowsTheFriendOnceWithNoGhostConversation() throws {
        var appState = makeAppState()
        XCTAssertTrue(appState.removeFriend(idA, deleteMessages: true))
        appState.handleIncomingRawFrame(try incomingWire(from: idA, msgId: "aaaaaaaaaaaaaaaa", text: "ghost?"))
        XCTAssertEqual(appState.unknownSenders.map(\.id), [idA])
        XCTAssertEqual(appState.dismissUnknownSender(idA), 1)

        // B re-adds A.
        try rePair(alex)
        appState = restart(appState)
        XCTAssertTrue(appState.isPaired(idA))
        XCTAssertTrue(appState.unknownSenders.isEmpty, "a paired friend is never an unknown sender")
        XCTAssertTrue(appState.conversationRows.isEmpty, "no ghost conversation")
        XCTAssertEqual(appState.friendsWithoutConversation.map(\.id), [idA], "exactly one row, under Friends")
    }

    /// Dismissing one unknown sender must not disturb a friend's conversation, the friendship, or the
    /// §6.1 dedup set (so an old msg_id still cannot be re-delivered).
    func testDismissalKeepsFriendshipsOtherConversationsAndTheDedupSet() throws {
        var appState = makeAppState()
        XCTAssertTrue(appState.sendMessage(to: alex, text: "To Alex"))
        let strangerWire = try incomingWire(from: idB, msgId: "bbbbbbbbbbbbbbbb", text: "unsolicited")
        appState.handleIncomingRawFrame(strangerWire)
        XCTAssertEqual(appState.unknownSenders.map(\.id), [idB])
        XCTAssertEqual(appState.conversationRows.map(\.id), [idA])

        XCTAssertEqual(appState.dismissUnknownSender(idB), 1)
        XCTAssertTrue(appState.isPaired(idA), "friendship untouched")
        XCTAssertEqual(appState.conversationRows.map(\.id), [idA], "other conversations untouched")

        // The dedup set still refuses the dismissed frame's msg_id.
        appState.handleIncomingRawFrame(strangerWire)
        XCTAssertTrue(appState.unknownSenders.isEmpty, "a replayed msg_id must not resurrect the row")

        appState = restart(appState)
        XCTAssertTrue(appState.unknownSenders.isEmpty)
        XCTAssertEqual(appState.conversationRows.map(\.id), [idA])
    }
}
