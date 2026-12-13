import Foundation

/// BUG bed618ec: the Conversations tab lists only friends that have at least one message, so
/// "Delete conversation" visibly removes the row. Paired friends without messages are listed
/// separately ("Friends") so a new chat can still be started.
enum ConversationList {
    /// Splits friends (already sorted by latest interaction) into conversation rows and friends
    /// without any local message, preserving the incoming order in both lists.
    static func split(
        sortedFriends: [PairedFriend],
        messages: [ChatMessage]
    ) -> (conversations: [PairedFriend], friendsWithoutMessages: [PairedFriend]) {
        var peersWithMessages = Set<Data>()
        for message in messages {
            peersWithMessages.insert(message.isOutgoing ? message.recipientId : message.senderId)
        }
        var conversations: [PairedFriend] = []
        var others: [PairedFriend] = []
        for friend in sortedFriends {
            if peersWithMessages.contains(friend.id) {
                conversations.append(friend)
            } else {
                others.append(friend)
            }
        }
        return (conversations, others)
    }
}

/// F-02: an inbound MSG can arrive from a phone we never paired with. The frame is stored, but the
/// Conversations tab used to walk paired friends only, so the message was invisible. One row per
/// unpaired sender, read-only (MSG is only composed to paired friends).
struct UnknownSender: Identifiable, Equatable {
    let id: Data
    let lastText: String
    let lastAt: Date
}

extension ConversationList {
    static func unknownSenders(
        messages: [ChatMessage],
        pairedIds: Set<Data>,
        ownId: Data
    ) -> [UnknownSender] {
        var latest: [Data: ChatMessage] = [:]
        for message in messages where !message.isOutgoing {
            let sender = message.senderId
            guard sender != ownId, !pairedIds.contains(sender) else { continue }
            if let current = latest[sender] {
                if message.createdAt > current.createdAt { latest[sender] = message }
            } else {
                latest[sender] = message
            }
        }
        return latest.values
            .sorted { $0.createdAt > $1.createdAt }
            .map { UnknownSender(id: $0.senderId, lastText: $0.text, lastAt: $0.createdAt) }
    }
}

/// STUCK-UNKNOWN-SENDER (b7636b55): one confirm-and-delete target for EVERY conversation the Messages tab can
/// show, so an unpaired sender (the F-02 row) gets exactly the same affordance — and the same wording — as a
/// friend's conversation. The defect was never deletion: `ConversationHistoryStore.deleteConversation` and
/// `AppState.deleteConversation(with:)` were always id-agnostic. Nothing in the UI called them for an id that
/// is not a `PairedFriend`, so the row could only be removed by wiping every conversation.
///
/// POLICY — delete, never block. A plain `MSG` frame carries no verified signature (`RelayEngine` verifies
/// BCAST / FRIEND_REQ / ACK / CONFIRM only), so `src_id` is an unauthenticated claim. Remembering a dismissed
/// id as blocked would let anyone nearby send one junk frame with a third party's id and thereby censor that
/// person's later messages. So a later message from the same id re-appears as a dismissible unknown-sender row:
/// F-02 ("never silently invisible") still holds, every row stays clearable, and each re-appearance needs a
/// fresh `msg_id` (the §6.1 dedup set refuses replays) plus radio presence, so it cannot be used to amplify.
struct ConversationDismissTarget: Equatable, Identifiable {
    let id: Data
    let displayName: String
    /// `true` for an unpaired inbound sender: the row is read-only apart from this dismissal.
    let isUnknownSender: Bool

    static func friend(_ friend: PairedFriend) -> ConversationDismissTarget {
        ConversationDismissTarget(id: friend.id, displayName: friend.displayName, isUnknownSender: false)
    }

    static func unknownSender(id: Data, displayName: String) -> ConversationDismissTarget {
        ConversationDismissTarget(id: id, displayName: displayName, isUnknownSender: true)
    }

    var confirmationTitle: String { "Delete conversation with \(displayName)?" }

    var confirmationMessage: String { "This deletes all messages with \(displayName) from this phone only." }
}

extension AppState {
    /// Friends with at least one message, newest conversation first.
    var conversationRows: [PairedFriend] {
        ConversationList.split(sortedFriends: sortedPairedFriends, messages: messages).conversations
    }

    /// Paired friends with no local messages (e.g. after "Delete conversation").
    var friendsWithoutConversation: [PairedFriend] {
        ConversationList.split(sortedFriends: sortedPairedFriends, messages: messages).friendsWithoutMessages
    }

    /// F-02: inbound senders that are not paired friends, newest first.
    var unknownSenders: [UnknownSender] {
        ConversationList.unknownSenders(
            messages: messages,
            pairedIds: Set(pairedFriends.map(\.id)),
            ownId: ownUserId
        )
    }
}
