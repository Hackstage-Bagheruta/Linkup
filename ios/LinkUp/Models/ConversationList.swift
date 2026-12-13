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
