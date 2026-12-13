import Foundation
import XCTest
@testable import LinkUp

/// STUCK-UNKNOWN-SENDER (b7636b55): a conversation with an unpaired sender must be dismissible from the
/// Messages tab like any friend's conversation, and dismissing must delete that sender's stored messages
/// for good (survives relaunch).
///
/// These are PURE model tests (`ConversationList` + `ConversationHistoryStore` + the dismissal target are
/// Foundation-only), so they also run on Linux without Xcode. The wiring through `AppState` (removeFriend,
/// delivering a real frame, the view binding) is covered by `UnknownSenderDismissalAppStateTests`, which
/// needs the app module and therefore a Mac.
final class UnknownSenderDismissalTests: XCTestCase {
    private let idMe = Data(hexString: "c3c3c3c3c3c3c3c3")!
    private let idFriend = Data(hexString: "a1a1a1a1a1a1a1a1")!
    private let idStranger = Data(hexString: "5e5e5e5e5e5e5e5e")!

    private var historyURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-stuck-history-\(UUID().uuidString).json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: historyURL)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func inbound(from sender: Data, id: String, text: String, at seconds: TimeInterval) -> ChatMessage {
        ChatMessage(
            id: Data(hexString: id)!,
            senderId: sender,
            recipientId: idMe,
            text: text,
            createdAt: Date(timeIntervalSince1970: seconds),
            isOutgoing: false,
            delivered: true
        )
    }

    private func store() -> ConversationHistoryStore {
        ConversationHistoryStore(fileURL: historyURL)
    }

    /// Writes a snapshot and reads it back from disk, i.e. what a relaunch does.
    private func afterRelaunch(mutating snapshot: ConversationHistoryStore.Snapshot) -> ConversationHistoryStore.Snapshot {
        store().save(snapshot)
        return store().load()
    }

    private func unknownIds(_ messages: [ChatMessage], paired: Set<Data> = []) -> [Data] {
        ConversationList.unknownSenders(messages: messages, pairedIds: paired, ownId: idMe).map(\.id)
    }

    // MARK: - 1. Dismiss removes the row AND the stored messages, across a relaunch

    /// The human lead's repro: B removes A while A's message is still in flight, the message lands, and the
    /// row cannot be dismissed. Dismissing must clear the row and the stored text, and stay cleared.
    func testDismissUnknownSenderRemovesRowAndStoredMessagesAcrossRelaunch() {
        let strangerText = inbound(from: idStranger, id: "1000000000000051", text: "hey", at: 1_000)
        let friendText = inbound(from: idFriend, id: "10000000000000a1", text: "from my friend", at: 1_001)
        var snapshot = ConversationHistoryStore.Snapshot(
            messages: [strangerText, friendText],
            interactionSequenceByPeerId: [:]
        )

        // The row the Messages tab shows for the unknown sender, and the dismissal it must offer.
        XCTAssertEqual(unknownIds(snapshot.messages, paired: [idFriend]), [idStranger])

        let target = ConversationDismissTarget.unknownSender(id: idStranger, displayName: "5e5e5e5e")
        XCTAssertTrue(target.isUnknownSender)
        XCTAssertEqual(target.id, idStranger)

        // Exactly what AppState.dismissUnknownSender(_:) does.
        let removed = ConversationHistoryStore.deleteConversation(with: idStranger, in: &snapshot)
        XCTAssertEqual(removed, 1)

        let reloaded = afterRelaunch(mutating: snapshot)
        XCTAssertTrue(unknownIds(reloaded.messages, paired: [idFriend]).isEmpty, "row must stay gone")
        XCTAssertEqual(reloaded.messages.map(\.text), ["from my friend"], "the stranger's text must be gone from disk")
    }

    /// The storage primitive was never the bug (it is id-agnostic already); this pins it so a future change
    /// cannot silently break dismissal while the UI tests still pass.
    func testDeletingAnUnpairedSenderIdOnlyTouchesThatSender() {
        var snapshot = ConversationHistoryStore.Snapshot(
            messages: [
                inbound(from: idStranger, id: "1000000000000051", text: "spam 1", at: 1_000),
                inbound(from: idStranger, id: "1000000000000052", text: "spam 2", at: 1_001),
                inbound(from: idFriend, id: "10000000000000a1", text: "keep me", at: 1_002),
            ],
            interactionSequenceByPeerId: [idStranger: 7, idFriend: 3]
        )
        let removed = ConversationHistoryStore.deleteConversation(with: idStranger, in: &snapshot)
        XCTAssertEqual(removed, 2)
        XCTAssertEqual(snapshot.messages.map(\.text), ["keep me"])
        XCTAssertNil(snapshot.interactionSequenceByPeerId[idStranger])
        XCTAssertEqual(snapshot.interactionSequenceByPeerId[idFriend], 3)
    }

    // MARK: - 2. Policy: a later message from the same claimed id re-appears (no silent block)

    /// POLICY (b7636b55): dismissal deletes, it does not block. A plain MSG carries no verified signature
    /// (`RelayEngine` verifies BCAST/FRIEND_* only), so `src_id` is an unauthenticated claim; a permanent
    /// per-id silent block would let anyone nearby censor a third party's later messages by sending one junk
    /// frame with their id. Re-appearing keeps F-02 ("never silently invisible"), keeps the row dismissible,
    /// and needs a fresh `msg_id` (the §6.1 dedup set refuses replays) plus radio presence — no amplification.
    func testLaterMessageFromADismissedSenderReappearsAndIsDismissibleAgain() {
        var snapshot = ConversationHistoryStore.Snapshot(
            messages: [inbound(from: idStranger, id: "1000000000000051", text: "first", at: 1_000)],
            interactionSequenceByPeerId: [:]
        )
        ConversationHistoryStore.deleteConversation(with: idStranger, in: &snapshot)
        XCTAssertTrue(unknownIds(snapshot.messages).isEmpty)

        // A NEW msg_id from the same claimed id arrives after the dismissal.
        snapshot.messages.append(inbound(from: idStranger, id: "1000000000000052", text: "again", at: 2_000))
        XCTAssertEqual(unknownIds(snapshot.messages), [idStranger], "must not be silently blocked")

        // ... and it is dismissible again, with nothing accumulating that the UI cannot clear.
        let removedAgain = ConversationHistoryStore.deleteConversation(with: idStranger, in: &snapshot)
        XCTAssertEqual(removedAgain, 1)
        XCTAssertTrue(unknownIds(afterRelaunch(mutating: snapshot).messages).isEmpty)
    }

    // MARK: - 3. Re-pair: no ghost duplicate

    func testRePairingAfterDismissShowsTheFriendOnceWithNoGhostConversation() {
        var snapshot = ConversationHistoryStore.Snapshot(
            messages: [inbound(from: idFriend, id: "10000000000000a1", text: "hi", at: 1_000)],
            interactionSequenceByPeerId: [:]
        )
        // B dismissed the conversation while A was unpaired...
        ConversationHistoryStore.deleteConversation(with: idFriend, in: &snapshot)
        // ... and then re-added A.
        let paired: Set<Data> = [idFriend]
        let split = ConversationList.split(
            sortedFriends: [PairedFriend(id: idFriend, displayName: "Alex", pairedAt: Date(timeIntervalSince1970: 1))],
            messages: snapshot.messages
        )
        XCTAssertTrue(split.conversations.isEmpty, "no ghost conversation with messages")
        XCTAssertEqual(split.friendsWithoutMessages.map(\.id), [idFriend], "the friend appears exactly once, under Friends")
        XCTAssertTrue(unknownIds(snapshot.messages, paired: paired).isEmpty, "a paired friend is never an unknown sender")
    }

    /// If the user instead chose "Remove, keep messages", re-pairing re-attaches the stored conversation to
    /// the friend row — still exactly one row, never an unknown-sender duplicate.
    func testRePairingWithKeptMessagesYieldsOneRowAndNoUnknownDuplicate() {
        let snapshot = ConversationHistoryStore.Snapshot(
            messages: [inbound(from: idFriend, id: "10000000000000a1", text: "hi", at: 1_000)],
            interactionSequenceByPeerId: [:]
        )
        let paired: Set<Data> = [idFriend]
        let split = ConversationList.split(
            sortedFriends: [PairedFriend(id: idFriend, displayName: "Alex", pairedAt: Date(timeIntervalSince1970: 1))],
            messages: snapshot.messages
        )
        XCTAssertEqual(split.conversations.map(\.id), [idFriend])
        XCTAssertTrue(unknownIds(snapshot.messages, paired: paired).isEmpty)
    }

    // MARK: - 4. In-flight: friend removed while the frame is still in the relay path

    /// `removeFriend` only drops the pairing; a frame still in flight is delivered by the one receive path and
    /// stored as an unpaired inbound row. That row must be dismissible, so the state is always clearable.
    func testFrameDeliveredAfterRemovalLandsInTheDismissibleUnknownBucket() {
        // B removed A, so A is no longer paired — `pairedIds` is empty.
        var snapshot = ConversationHistoryStore.Snapshot(messages: [], interactionSequenceByPeerId: [:])
        XCTAssertTrue(unknownIds(snapshot.messages).isEmpty)

        // The in-flight frame arrives afterwards and is stored (F-02 keeps it visible).
        snapshot.messages.append(inbound(from: idFriend, id: "10000000000000a1", text: "in flight", at: 1_000))
        XCTAssertEqual(unknownIds(snapshot.messages), [idFriend], "delivered into the unknown bucket, not dropped")

        // ... and the bucket is dismissible, so nothing can sit there unremovably.
        XCTAssertEqual(ConversationHistoryStore.deleteConversation(with: idFriend, in: &snapshot), 1)
        XCTAssertTrue(unknownIds(afterRelaunch(mutating: snapshot).messages).isEmpty)
    }
}
