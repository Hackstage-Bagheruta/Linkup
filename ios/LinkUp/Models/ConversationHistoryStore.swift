import Foundation

/// Local direct-message history persistence (LOW-7, Android parity with `ConversationHistoryStore.kt`).
///
/// Strictly decoupled from paired friends (UserDefaults) and from the §6.1 relay dedup seen set
/// (`RelayEngine` / `dedup-seen-set.json`): deleting a conversation rewrites ONLY this file, so
/// friendships survive and previously seen `msg_id`s are never re-delivered.
///
/// Stored as a single JSON document in app-private Application Support, written atomically.
/// A `nil` file URL makes the store purely in-memory (used by tests and non-standard defaults).
struct ConversationHistoryStore {
    struct Snapshot: Equatable {
        var messages: [ChatMessage]
        /// Monotonic last-interaction sequence per peer `user_id` (conversation sort tie-break).
        var interactionSequenceByPeerId: [Data: UInt64]
        /// MSG-STATUS: outgoing `msg_id`s already handed over to at least one nearby phone ("Sent").
        var handedOffMessageIds: Set<Data> = []

        static let empty = Snapshot(messages: [], interactionSequenceByPeerId: [:])
    }

    private struct FileFormat: Codable {
        var version: Int
        var messages: [ChatMessage]
        /// Keyed by lowercase hex `user_id` so the JSON stays a plain object.
        var interactionSequence: [String: UInt64]
        /// MSG-STATUS (optional, so files written before it still load): hex `msg_id`s handed off.
        var handedOffMessageIds: [String]?
    }

    static let formatVersion = 1

    let fileURL: URL?

    init(fileURL: URL?) {
        self.fileURL = fileURL
    }

    /// Loads the persisted history. Missing, unreadable, or unknown-version files yield an empty
    /// snapshot so the app never crashes on boot.
    func load() -> Snapshot {
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(FileFormat.self, from: data),
              decoded.version == Self.formatVersion else {
            return .empty
        }
        var sequences: [Data: UInt64] = [:]
        for (hex, seq) in decoded.interactionSequence {
            if let peerId = Data(hexString: hex) {
                sequences[peerId] = seq
            }
        }
        let handedOff = Set((decoded.handedOffMessageIds ?? []).compactMap { Data(hexString: $0) })
        return Snapshot(
            messages: decoded.messages,
            interactionSequenceByPeerId: sequences,
            handedOffMessageIds: handedOff
        )
    }

    /// Best-effort atomic write; failures are swallowed so BLE/UI paths never crash.
    func save(_ snapshot: Snapshot) {
        guard let fileURL else { return }
        var sequences: [String: UInt64] = [:]
        for (peerId, seq) in snapshot.interactionSequenceByPeerId {
            sequences[peerId.hexString] = seq
        }
        // Only keep "handed off" ids for messages that still exist (deleted conversations drop theirs).
        let existingIds = Set(snapshot.messages.map(\.id))
        let handedOff = snapshot.handedOffMessageIds.filter { existingIds.contains($0) }
        let file = FileFormat(
            version: Self.formatVersion,
            messages: snapshot.messages,
            interactionSequence: sequences,
            handedOffMessageIds: handedOff.map(\.hexString).sorted()
        )
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(file)
            #if os(iOS)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: fileURL, options: [.atomic])
            #endif
        } catch {
            // Best-effort persistence.
        }
    }

    // MARK: - Pure deletion helpers

    /// `true` if `message` belongs to the 1:1 conversation with `peerId`.
    static func message(_ message: ChatMessage, belongsTo peerId: Data) -> Bool {
        message.isOutgoing ? message.recipientId == peerId : message.senderId == peerId
    }

    /// Removes all messages exchanged with `peerId` and its interaction sequence.
    /// Returns the number of removed messages.
    @discardableResult
    static func deleteConversation(with peerId: Data, in snapshot: inout Snapshot) -> Int {
        let before = snapshot.messages.count
        snapshot.messages.removeAll { message($0, belongsTo: peerId) }
        snapshot.interactionSequenceByPeerId.removeValue(forKey: peerId)
        return before - snapshot.messages.count
    }
}
