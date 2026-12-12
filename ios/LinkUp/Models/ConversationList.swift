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

extension AppState {
    /// Friends with at least one message, newest conversation first.
    var conversationRows: [PairedFriend] {
        ConversationList.split(sortedFriends: sortedPairedFriends, messages: messages).conversations
    }

    /// Paired friends with no local messages (e.g. after "Delete conversation").
    var friendsWithoutConversation: [PairedFriend] {
        ConversationList.split(sortedFriends: sortedPairedFriends, messages: messages).friendsWithoutMessages
    }
}
