import Foundation

/// Helper for composing editable Romanian festival POI meeting-point messages (task `10e71343`).
/// Uses only the POI display name — never shares GPS coordinates, never alters wire protocol or storage.
public enum POIMeetingComposer {
    /// Builds the default prefilled Romanian meeting message for a selected festival POI.
    public static func defaultMessage(for poiName: String) -> String {
        let trimmed = poiName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Ne întâlnim aici?"
        }
        return "Ne întâlnim la \(trimmed)?"
    }
}

/// Drives recipient selection, editable meeting text, explicit confirmation, and failure handling
/// for sending a festival map POI meeting point to an already-paired friend (`10e71343`).
@MainActor
final class POIMeetingDraftController: ObservableObject {
    let poiName: String

    @Published var selectedFriendId: Data?
    @Published var messageText: String
    @Published var isConfirmationPresented: Bool = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var didSendSuccessfully: Bool = false
    @Published private(set) var lastSentRecipientName: String?

    init(poiName: String) {
        self.poiName = poiName
        self.messageText = POIMeetingComposer.defaultMessage(for: poiName)
    }

    var trimmedMessage: String {
        messageText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedUTF8ByteCount: Int {
        trimmedMessage.utf8.count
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
            errorMessage = "Nu ai prieteni adăugați încă. Scanează codul QR al unui prieten din tab-ul Conversations."
            isConfirmationPresented = false
            return false
        }
        guard selectedFriend(in: pairedFriends) != nil else {
            errorMessage = "Alege un prieten înainte de a trimite mesajul."
            isConfirmationPresented = false
            return false
        }
        let byteCount = trimmedUTF8ByteCount
        guard byteCount >= BLEConstants.minMsgPayloadSize,
              byteCount <= BLEConstants.maxMsgPayloadSize else {
            errorMessage = "Mesajul trebuie să aibă între 1 și \(BLEConstants.maxMsgPayloadSize) de bytes UTF-8."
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
            errorMessage = "Prietenul selectat nu mai este în lista de prieteni."
            didSendSuccessfully = false
            return false
        }

        let text = trimmedMessage
        let byteCount = text.utf8.count
        guard byteCount >= BLEConstants.minMsgPayloadSize,
              byteCount <= BLEConstants.maxMsgPayloadSize else {
            errorMessage = "Mesajul trebuie să aibă între 1 și \(BLEConstants.maxMsgPayloadSize) de bytes UTF-8."
            didSendSuccessfully = false
            return false
        }

        if sendAction(friend, text) {
            errorMessage = nil
            didSendSuccessfully = true
            lastSentRecipientName = friend.displayName
            return true
        } else {
            errorMessage = "Mesajul nu a putut fi trimis către \(friend.displayName). Încearcă din nou."
            didSendSuccessfully = false
            return false
        }
    }
}
