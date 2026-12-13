import XCTest
@testable import LinkUp

/// F-02: an inbound MSG from a phone we never paired with must produce a visible Unknown Sender
/// row (one per sender, latest text), without inventing a paired friend or an outgoing message.
final class UnknownSendersTests: XCTestCase {
    private let own = Data(repeating: 0xAA, count: 8)
    private let bob = Data(repeating: 0xBB, count: 8)
    private let cleo = Data(repeating: 0xCC, count: 8)

    private func message(
        _ sender: Data,
        to recipient: Data? = nil,
        text: String,
        at seconds: TimeInterval,
        outgoing: Bool = false
    ) -> ChatMessage {
        ChatMessage(
            id: Data(repeating: UInt8(seconds), count: 8),
            senderId: sender,
            recipientId: recipient ?? own,
            text: text,
            createdAt: Date(timeIntervalSince1970: seconds),
            isOutgoing: outgoing
        )
    }

    func testInboundFromUnpairedSenderBecomesOneRowWithLatestText() {
        let rows = ConversationList.unknownSenders(
            messages: [
                message(bob, text: "old", at: 100),
                message(bob, text: "new", at: 200),
                message(cleo, text: "hi from Cleo", at: 150),
            ],
            pairedIds: [],
            ownId: own
        )
        XCTAssertEqual(rows.map(\.id), [bob, cleo], "newest sender first")
        XCTAssertEqual(rows.first?.lastText, "new")
        XCTAssertEqual(rows.first?.lastAt, Date(timeIntervalSince1970: 200))
    }

    func testPairedOwnAndOutgoingMessagesAreNeverUnknownRows() {
        let rows = ConversationList.unknownSenders(
            messages: [
                message(bob, text: "I am a friend", at: 100),
                message(own, text: "to myself", at: 110),
                message(own, to: cleo, text: "outgoing to unpaired", at: 120, outgoing: true),
            ],
            pairedIds: [bob],
            ownId: own
        )
        XCTAssertTrue(rows.isEmpty)
    }

    func testNoUnknownRowsWhenEverythingIsPaired() {
        let rows = ConversationList.unknownSenders(
            messages: [message(bob, text: "hi", at: 100)],
            pairedIds: [bob],
            ownId: own
        )
        XCTAssertTrue(rows.isEmpty)
    }
}
