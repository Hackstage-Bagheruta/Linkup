import Foundation

/// Helper for composing editable English festival POI meeting-point messages (task `10e71343`).
/// MEET-1 (584a9bee) adds the place's map link as the last line; the user's own GPS position is never shared.
public enum POIMeetingComposer {
    /// Builds the default prefilled meeting message for a selected festival POI.
    public static func defaultMessage(for poiName: String) -> String {
        let trimmed = poiName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Meet here?"
        }
        return "Meet at \(trimmed)?"
    }
}

/// Drives recipient selection, editable meeting text, explicit confirmation, and failure handling
/// for sending a festival map POI meeting point to an already-paired friend (`10e71343`).
@MainActor
final class POIMeetingDraftController: ObservableObject {
    let poiName: String
    /// MEET-1: the festival map place (POI id + map coordinates). Nil = plain text, no link line.
    let place: MeetLink.Target?

    @Published var selectedFriendId: Data?
    @Published var messageText: String
    @Published var isConfirmationPresented: Bool = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var didSendSuccessfully: Bool = false
    @Published private(set) var lastSentRecipientName: String?

    init(poiName: String, place: MeetLink.Target? = nil) {
        self.poiName = poiName
        self.place = place
        self.messageText = POIMeetingComposer.defaultMessage(for: poiName)
    }

    var trimmedMessage: String {
        messageText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedUTF8ByteCount: Int {
        trimmedMessage.utf8.count
    }

    /// The MSG text actually sent: the sentence plus, for a map place, the MEET-1 link line
    /// (the sentence is shortened if needed, never the link; docs/spec/MEET-1.md §2).
    var outgoingText: String {
        guard let place,
              let formatted = try? MeetLink.formatMessage(
                sentence: trimmedMessage,
                poiId: place.poiId,
                latitude: place.latitude,
                longitude: place.longitude
              ) else {
            return trimmedMessage
        }
        return formatted.message
    }

    func selectedFriend(in pairedFriends: [PairedFriend]) -> PairedFriend? {
        guard let selectedFriendId else { return nil }
        return pairedFriends.first { $0.id == selectedFriendId }
    }

    func canRequestConfirmation(pairedFriends: [PairedFriend]) -> Bool {
        guard !pairedFriends.isEmpty,
              selectedFriend(in: pairedFriends) != nil else {
            return false
        }
        let byteCount = trimmedUTF8ByteCount
        return byteCount >= BLEConstants.minMsgPayloadSize && byteCount <= BLEConstants.maxMsgPayloadSize
    }

    /// Validates recipient and text, then opens the explicit confirmation gate without sending.
    @discardableResult
    func requestConfirmation(pairedFriends: [PairedFriend]) -> Bool {
        didSendSuccessfully = false
        guard !pairedFriends.isEmpty else {
            errorMessage = "No friends added yet. Scan a friend's LinkUp code in Conversations first."
            isConfirmationPresented = false
            return false
        }
        guard selectedFriend(in: pairedFriends) != nil else {
            errorMessage = "Choose a friend before sending."
            isConfirmationPresented = false
            return false
        }
        let byteCount = trimmedUTF8ByteCount
        guard byteCount >= BLEConstants.minMsgPayloadSize,
              byteCount <= BLEConstants.maxMsgPayloadSize else {
            errorMessage = "Choose a shorter message."
            isConfirmationPresented = false
            return false
        }

        errorMessage = nil
        isConfirmationPresented = true
        return true
    }

    /// Cancels the confirmation dialog without sending anything.
    func cancelConfirmation() {
        isConfirmationPresented = false
    }

    /// Cancels the whole meeting draft without sending anything.
    func cancelDraft() {
        isConfirmationPresented = false
        didSendSuccessfully = false
    }

    /// Sends the edited message ONLY after explicit confirmation via `requestConfirmation`.
    @discardableResult
    func confirmAndSend(
        pairedFriends: [PairedFriend],
        sendAction: (PairedFriend, String) -> Bool
    ) -> Bool {
        guard isConfirmationPresented else {
            return false
        }
        isConfirmationPresented = false

        guard let friend = selectedFriend(in: pairedFriends) else {
            errorMessage = "Selected friend is no longer in your friends list."
            didSendSuccessfully = false
            return false
        }

        let byteCount = trimmedUTF8ByteCount
        let text = outgoingText
        guard byteCount >= BLEConstants.minMsgPayloadSize,
              byteCount <= BLEConstants.maxMsgPayloadSize,
              text.utf8.count <= BLEConstants.maxMsgPayloadSize else {
            errorMessage = "Choose a shorter message."
            didSendSuccessfully = false
            return false
        }

        if sendAction(friend, text) {
            errorMessage = nil
            didSendSuccessfully = true
            lastSentRecipientName = friend.displayName
            return true
        } else {
            errorMessage = "Couldn't send message to \(friend.displayName). Please try again."
            didSendSuccessfully = false
            return false
        }
    }
}
