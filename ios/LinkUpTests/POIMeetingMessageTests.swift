import Foundation
import XCTest
@testable import LinkUp

@MainActor
final class POIMeetingMessageTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    private let friendAId = Data(hexString: "a1a1a1a1a1a1a1a1")!
    private let friendBId = Data(hexString: "b2b2b2b2b2b2b2b2")!

    private var friendA: PairedFriend {
        PairedFriend(id: friendAId, displayName: "Alex", pairedAt: Date(timeIntervalSince1970: 1_750_000_010))
    }

    private var friendB: PairedFriend {
        PairedFriend(id: friendBId, displayName: "Mia", pairedAt: Date(timeIntervalSince1970: 1_750_000_020))
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "linkup.tests.poimeeting.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        try super.tearDownWithError()
    }

    private func makeAppState(withFriends friends: [PairedFriend]) throws -> AppState {
        if !friends.isEmpty {
            defaults.set(try JSONEncoder().encode(friends), forKey: "linkup.pairedFriends.v1")
        }
        return AppState(
            userDefaults: defaults,
            dedupStorageURL: nil,
            messageHistoryStorageURL: nil
        )
    }

    // MARK: - 1. POI Selection Prefills Exact POI Without Coordinates

    func testPOISelectionPrepopulatesExactPOINameWithoutCoordinates() {
        let stageDraft = POIMeetingDraftController(poiName: "Main Stage")
        XCTAssertEqual(stageDraft.messageText, "Meet at Main Stage?")
        XCTAssertTrue(stageDraft.messageText.contains("Main Stage"))
        XCTAssertFalse(stageDraft.messageText.contains("43."))
        XCTAssertFalse(stageDraft.messageText.contains("28."))

        let medicalDraft = POIMeetingDraftController(poiName: "Medical Tent")
        XCTAssertEqual(medicalDraft.messageText, "Meet at Medical Tent?")
    }

    // MARK: - 2. Edited Text Retained & Sent Verbatim Into Existing Conversation

    func testEditedTextIsRetainedAndDeliveredToRecipientConversation() throws {
        let appState = try makeAppState(withFriends: [friendA, friendB])
        let controller = POIMeetingDraftController(poiName: "Main Stage")

        controller.selectedFriendId = friendA.id
        controller.messageText = "Meet at Main Stage by the sound tower in 10 min?"

        XCTAssertTrue(controller.requestConfirmation(pairedFriends: appState.pairedFriends))
        XCTAssertTrue(controller.isConfirmationPresented)
        XCTAssertTrue(appState.messages.isEmpty, "Must not send before explicit confirmation")

        let sent = controller.confirmAndSend(pairedFriends: appState.pairedFriends) { friend, text in
            appState.sendMessage(to: friend, text: text)
        }

        XCTAssertTrue(sent)
        XCTAssertTrue(controller.didSendSuccessfully)
        XCTAssertFalse(controller.isConfirmationPresented)
        XCTAssertNil(controller.errorMessage)

        // Appears in Alex's existing conversation; Mia's conversation stays untouched
        let alexMessages = appState.messages(for: friendA)
        XCTAssertEqual(alexMessages.count, 1)
        XCTAssertEqual(alexMessages[0].text, "Meet at Main Stage by the sound tower in 10 min?")
        XCTAssertTrue(alexMessages[0].isOutgoing)
        XCTAssertTrue(appState.messages(for: friendB).isEmpty)
        XCTAssertEqual(appState.sortedPairedFriends.first?.id, friendA.id)
        XCTAssertEqual(appState.relayEngine.queuedCount, 1)
    }

    // MARK: - 3. No Send Before Confirmation & Cancel Sends Nothing

    func testNoSendBeforeConfirmationAndCancelSendsNothing() throws {
        let appState = try makeAppState(withFriends: [friendA])
        let controller = POIMeetingDraftController(poiName: "Food Court")
        controller.selectedFriendId = friendA.id

        // Calling confirmAndSend without requestConfirmation must refuse and send nothing
        var sendCallCount = 0
        let premature = controller.confirmAndSend(pairedFriends: appState.pairedFriends) { friend, text in
            sendCallCount += 1
            return appState.sendMessage(to: friend, text: text)
        }
        XCTAssertFalse(premature)
        XCTAssertEqual(sendCallCount, 0)
        XCTAssertTrue(appState.messages.isEmpty)

        // Request confirmation then cancel -> sends nothing
        XCTAssertTrue(controller.requestConfirmation(pairedFriends: appState.pairedFriends))
        XCTAssertTrue(controller.isConfirmationPresented)
        controller.cancelConfirmation()
        XCTAssertFalse(controller.isConfirmationPresented)
        XCTAssertTrue(appState.messages.isEmpty)
        XCTAssertEqual(appState.relayEngine.queuedCount, 0)

        // Cancel draft -> sends nothing
        controller.cancelDraft()
        XCTAssertFalse(controller.didSendSuccessfully)
        XCTAssertTrue(appState.messages.isEmpty)
    }

    // MARK: - 4. No Recipient Selected Cannot Send

    func testNoRecipientSelectionBlocksConfirmationAndSend() throws {
        let appState = try makeAppState(withFriends: [friendA, friendB])
        let controller = POIMeetingDraftController(poiName: "Garden Stage")

        XCTAssertNil(controller.selectedFriendId)
        XCTAssertFalse(controller.canRequestConfirmation(pairedFriends: appState.pairedFriends))
        XCTAssertFalse(controller.requestConfirmation(pairedFriends: appState.pairedFriends))
        XCTAssertFalse(controller.isConfirmationPresented)
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertTrue(appState.messages.isEmpty)
    }

    // MARK: - 5. No Paired Friends Shows Clear State & Blocks Send

    func testNoPairedFriendsBlocksSendWithClearError() throws {
        let appState = try makeAppState(withFriends: [])
        let controller = POIMeetingDraftController(poiName: "Main Stage")

        XCTAssertFalse(controller.canRequestConfirmation(pairedFriends: appState.pairedFriends))
        XCTAssertFalse(controller.requestConfirmation(pairedFriends: appState.pairedFriends))
        XCTAssertFalse(controller.isConfirmationPresented)
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertTrue(appState.messages.isEmpty)
    }

    // MARK: - 6. Send Failure Retains Edited Text & Surfaces Error

    func testSendFailureRetainsEditedTextAndSurfacesError() throws {
        let appState = try makeAppState(withFriends: [friendA])
        let controller = POIMeetingDraftController(poiName: "Water Station")
        controller.selectedFriendId = friendA.id
        controller.messageText = "Meet at Water Station after the set!"

        XCTAssertTrue(controller.requestConfirmation(pairedFriends: appState.pairedFriends))
        let result = controller.confirmAndSend(pairedFriends: appState.pairedFriends) { _, _ in
            return false // simulate transport/encode failure
        }

        XCTAssertFalse(result)
        XCTAssertFalse(controller.didSendSuccessfully)
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertEqual(controller.messageText, "Meet at Water Station after the set!")
        XCTAssertTrue(appState.messages.isEmpty)
    }

    // MARK: - MEET-1: map place adds the link line; the sentence is shortened, never the link

    func testMapPlaceAppendsMeetLinkAndFitsByteLimit() throws {
        let appState = try makeAppState(withFriends: [friendA])
        let place = MeetLink.Target(poiId: "stage-main", latitude: 43.96585, longitude: 28.64305)
        let controller = POIMeetingDraftController(poiName: "Main Stage", place: place)
        controller.selectedFriendId = friendA.id
        XCTAssertEqual(controller.outgoingText,
                       "Meet at Main Stage?\nlinkup://meet?poi=stage-main&lat=43.965850&lon=28.643050")

        controller.messageText = String(repeating: "Meet at the very long garden lounge. ", count: 7)
        XCTAssertLessThanOrEqual(controller.trimmedUTF8ByteCount, BLEConstants.maxMsgPayloadSize)
        XCTAssertTrue(controller.requestConfirmation(pairedFriends: appState.pairedFriends))
        XCTAssertTrue(controller.confirmAndSend(pairedFriends: appState.pairedFriends) { friend, text in
            appState.sendMessage(to: friend, text: text)
        })
        let sent = try XCTUnwrap(appState.messages(for: friendA).first?.text)
        XCTAssertLessThanOrEqual(sent.utf8.count, BLEConstants.maxMsgPayloadSize)
        XCTAssertTrue(sent.hasSuffix("\nlinkup://meet?poi=stage-main&lat=43.965850&lon=28.643050"))
        XCTAssertEqual(MeetLink.parse(sent)?.place.poiId, "stage-main")
    }

    // MARK: - 7. Oversized Text Blocked Before Sending

    func testOversizedMessageBlockedWithoutSending() throws {
        let appState = try makeAppState(withFriends: [friendA])
        let controller = POIMeetingDraftController(poiName: "Main Stage")
        controller.selectedFriendId = friendA.id
        controller.messageText = String(repeating: "a", count: BLEConstants.maxMsgPayloadSize + 1)

        XCTAssertFalse(controller.canRequestConfirmation(pairedFriends: appState.pairedFriends))
        XCTAssertFalse(controller.requestConfirmation(pairedFriends: appState.pairedFriends))
        // Byte limit, so no character count is promised (docs/design/terminology.md).
        XCTAssertEqual(controller.errorMessage, "Choose a shorter message.")
        XCTAssertTrue(appState.messages.isEmpty)
    }
}
