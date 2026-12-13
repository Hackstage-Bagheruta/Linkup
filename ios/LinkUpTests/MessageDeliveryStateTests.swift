import Foundation
import XCTest
@testable import LinkUp

/// MSG-STATUS: Sending -> Sent -> Delivered / Not delivered (UI only, no wire change).
@MainActor
final class MessageDeliveryStateTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var dedupURL: URL!
    private var historyURL: URL!

    private let idMe = Data(hexString: "c3c3c3c3c3c3c3c3")!
    private let idA = Data(hexString: "a1a1a1a1a1a1a1a1")!
    private let idRelay = Data(hexString: "d4d4d4d4d4d4d4d4")!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "org.linkup.tests.msgstatus.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(idMe, forKey: "linkup.ownUserId.v1")
        defaults.set("Me", forKey: "linkup.displayName.v1")
        let tmp = FileManager.default.temporaryDirectory
        dedupURL = tmp.appendingPathComponent("linkup-msgstatus-dedup-\(UUID().uuidString).json")
        historyURL = tmp.appendingPathComponent("linkup-msgstatus-history-\(UUID().uuidString).json")
        defaults.set(try JSONEncoder().encode([alex]), forKey: "linkup.pairedFriends.v1")
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dedupURL)
        try? FileManager.default.removeItem(at: historyURL)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private var alex: PairedFriend {
        PairedFriend(id: idA, displayName: "Alex", pairedAt: Date(timeIntervalSince1970: 1_797_064_810))
    }

    private func makeAppState() -> AppState {
        AppState(userDefaults: defaults, dedupStorageURL: dedupURL, messageHistoryStorageURL: historyURL)
    }

    private func restart(_ appState: AppState) -> AppState {
        appState.relayEngine.flushDedupPersistence()
        // BUGHUNT-1 F5: history persistence is off the main actor now, so a restart has to drain it first.
        appState.flushHistoryPersistence()
        return makeAppState()
    }

    /// Sends "Hi" to Alex and returns the outgoing message.
    private func send(_ appState: AppState, _ text: String = "Hi") throws -> ChatMessage {
        XCTAssertTrue(appState.sendMessage(to: alex, text: text))
        return try XCTUnwrap(appState.messages.last { $0.isOutgoing && $0.text == text })
    }

    private func receiptWire(for msgId: Data, receiptId: String) throws -> Data {
        let frame = LinkUpFrame(
            type: .receipt,
            flags: [],
            hopCount: 0,
            maxHops: 2,
            msgId: try XCTUnwrap(Data(hexString: receiptId)),
            createdAt: UInt32(Date().timeIntervalSince1970),
            ttlSec: 3600,
            srcId: idA,
            dstId: idMe,
            hopTrace: [],
            payload: msgId,
            signature: nil
        )
        return try frame.encode()
    }

    private func state(_ appState: AppState, _ id: Data, now: Date = Date()) -> MessageDeliveryState? {
        guard let message = appState.messages.first(where: { $0.id == id }) else { return nil }
        return appState.deliveryState(of: message, now: now)
    }

    // MARK: - Pure state machine

    func testResolveOrder() {
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)
        XCTAssertEqual(MessageDeliveryState.resolve(delivered: false, handedOff: false, createdAt: t0, now: t0), .sending)
        XCTAssertEqual(MessageDeliveryState.resolve(delivered: false, handedOff: true, createdAt: t0, now: t0), .sent)
        XCTAssertEqual(MessageDeliveryState.resolve(delivered: true, handedOff: false, createdAt: t0, now: t0), .delivered)
        // TTL boundary: still waiting at exactly created_at + ttl, expired one second later.
        XCTAssertEqual(MessageDeliveryState.resolve(delivered: false, handedOff: true, createdAt: t0, now: t0 + 3600), .sent)
        XCTAssertEqual(MessageDeliveryState.resolve(delivered: false, handedOff: true, createdAt: t0, now: t0 + 3601), .notDelivered)
        XCTAssertEqual(MessageDeliveryState.resolve(delivered: false, handedOff: false, createdAt: t0, now: t0 + 3601), .notDelivered)
        // A receipt wins even after the TTL.
        XCTAssertEqual(MessageDeliveryState.resolve(delivered: true, handedOff: false, createdAt: t0, now: t0 + 9999), .delivered)
    }

    func testPlainWordsNoProtocolJargon() {
        let all: [MessageDeliveryState] = [.sending, .sent, .delivered, .notDelivered]
        XCTAssertEqual(all.map(\.title), ["Sending…", "Sent", "Delivered", "Not delivered"])
        for title in all.map(\.title) {
            XCTAssertFalse(title.uppercased().contains("ACK"))
            XCTAssertFalse(title.uppercased().contains("RECEIPT"))
        }
    }

    // MARK: - AppState transitions

    func testQueuedThenSentThenDelivered() throws {
        let appState = makeAppState()
        let message = try send(appState)
        XCTAssertEqual(state(appState, message.id), .sending)

        appState.markMessageHandedOff(message.id)
        XCTAssertEqual(state(appState, message.id), .sent)

        appState.handleIncomingRawFrame(try receiptWire(for: message.id, receiptId: "e1e1e1e1e1e1e1e1"))
        XCTAssertEqual(state(appState, message.id), .delivered)
    }

    func testQueuedThenExpired() throws {
        let appState = makeAppState()
        let message = try send(appState)
        XCTAssertEqual(state(appState, message.id, now: message.createdAt + 3601), .notDelivered)
    }

    func testReceiptBeforeSentEventStaysDelivered() throws {
        let appState = makeAppState()
        let message = try send(appState)
        appState.handleIncomingRawFrame(try receiptWire(for: message.id, receiptId: "e2e2e2e2e2e2e2e2"))
        XCTAssertEqual(state(appState, message.id), .delivered)

        appState.markMessageHandedOff(message.id)
        XCTAssertEqual(state(appState, message.id), .delivered, "A late hand-off never downgrades Delivered")
    }

    func testDuplicateReceiptKeepsFirstTrace() throws {
        let appState = makeAppState()
        let message = try send(appState)
        appState.handleIncomingRawFrame(try receiptWire(for: message.id, receiptId: "e3e3e3e3e3e3e3e3"))
        let firstTrace = appState.messages.first { $0.id == message.id }?.receiptTrace

        // Same receipt again (dedup drops it) and a second receipt with a new msg_id for the same message.
        appState.handleIncomingRawFrame(try receiptWire(for: message.id, receiptId: "e3e3e3e3e3e3e3e3"))
        appState.handleIncomingRawFrame(try receiptWire(for: message.id, receiptId: "e4e4e4e4e4e4e4e4"))
        XCTAssertEqual(state(appState, message.id), .delivered)
        XCTAssertEqual(appState.messages.first { $0.id == message.id }?.receiptTrace, firstTrace)
        XCTAssertEqual(appState.messages.filter { $0.id == message.id }.count, 1)
    }

    func testHandOffOfUnknownOrIncomingIdIsIgnored() throws {
        let appState = makeAppState()
        let relayedId = try XCTUnwrap(Data(hexString: "f0f0f0f0f0f0f0f0"))
        appState.markMessageHandedOff(relayedId)
        XCTAssertTrue(appState.handedOffMessageIds.isEmpty, "Relayed frames are not our messages")
    }

    func testStatePersistsAcrossRestart() throws {
        var appState = makeAppState()
        let sentMessage = try send(appState, "Sent one")
        let deliveredMessage = try send(appState, "Delivered one")
        let queuedMessage = try send(appState, "Queued one")
        appState.markMessageHandedOff(sentMessage.id)
        appState.handleIncomingRawFrame(try receiptWire(for: deliveredMessage.id, receiptId: "e5e5e5e5e5e5e5e5"))

        appState = restart(appState)
        XCTAssertEqual(state(appState, sentMessage.id), .sent)
        XCTAssertEqual(state(appState, deliveredMessage.id), .delivered)
        XCTAssertEqual(state(appState, queuedMessage.id), .sending)
    }

    func testDeletingConversationDropsHandOffMarks() throws {
        var appState = makeAppState()
        let message = try send(appState)
        appState.markMessageHandedOff(message.id)
        appState.deleteConversation(with: idA)
        XCTAssertTrue(appState.handedOffMessageIds.isEmpty)

        appState = restart(appState)
        XCTAssertTrue(appState.handedOffMessageIds.isEmpty)
    }

    func testRetryResendsOnlyNotDeliveredMessages() throws {
        let appState = makeAppState()
        let message = try send(appState, "Are you there?")
        XCTAssertFalse(appState.retryMessage(message), "Still within TTL: nothing to retry")

        XCTAssertTrue(appState.retryMessage(message, now: message.createdAt + 3601))
        let outgoing = appState.messages(for: alex).filter(\.isOutgoing)
        XCTAssertEqual(outgoing.map(\.text), ["Are you there?"])
        XCTAssertNotEqual(outgoing.first?.id, message.id, "Retry sends a new message")
        XCTAssertEqual(state(appState, try XCTUnwrap(outgoing.first?.id)), .sending)
    }

    func testHistoryWrittenBeforeMsgStatusStillLoads() throws {
        // A LOW-7 history file without `handedOffMessageIds`.
        let legacy = """
        {"version":1,"messages":[],"interactionSequence":{}}
        """
        try Data(legacy.utf8).write(to: historyURL)
        let snapshot = ConversationHistoryStore(fileURL: historyURL).load()
        XCTAssertEqual(snapshot.handedOffMessageIds, [])
        XCTAssertEqual(snapshot.messages, [])
    }
}
