import Foundation

// ORG-IOS (task f0ff4363): the offline outbox that mirrors LOW-6 REPORT/VOTE/RESOLVE frames to
// `POST /device/v1/frames`, plus the `?since=` cursor of the announcements read.
//
// Contract points this file implements (docs/ops/ORGANIZER-PLATFORM.md §5.1/§5.3/§11):
// - the queue holds *frames*, not a report model: one entry per LOW-6 `msg_id`, carrying the exact signed bytes, so
//   the server decodes them with `core/reports/report.mjs` (no second decoder, no re-encoding);
// - idempotency is by `msg_id`, so a retry of a frame the server already applied is harmless;
// - offline degradation is explicit: exponential backoff `min(900, 30·2^(n−1))`, at most 50 items, entries survive a
//   relaunch, expired frames are dropped (the server would answer `400 expired` anyway);
// - nothing here touches BLE: plain value types plus one small JSON file. The BLE receive path only takes an
//   in-memory snapshot (`saveOffMain`), and the atomic write runs on the outbox's own utility queue — never inside a
//   CoreBluetooth callback.

public struct DeviceFrameOutbox: Equatable {
    /// Which LOW-6 frame the entry carries. The desk needs all three: a phone also posts frames it received over
    /// BLE (§5.1), which is how an offline reporter's REPORT reaches the organizers.
    public enum Kind: String, Codable, Equatable, Sendable {
        case report
        case vote
        case resolve

        /// Maps a decoded LOW-6 event body, or `nil` for a frame this transport must not post.
        public init?(eventBodyKind: String) {
            switch eventBodyKind {
            case "report": self = .report
            case "vote": self = .vote
            case "resolve": self = .resolve
            default: return nil
            }
        }
    }

    public struct Entry: Codable, Equatable, Sendable {
        /// Idempotency key: the LOW-6 `msg_id` of the frame, hex. One entry per id, reused on every retry.
        public let id: String
        /// The exact signed frame bytes, hex — the `frame` field of `POST /device/v1/frames`, byte for byte.
        public let frameHex: String
        public let kind: Kind
        /// Whether this phone originated the frame (vs. relaying one it received over BLE). Diagnostics only.
        public let isOwn: Bool
        /// `created_at` of the frame.
        public let createdAt: UInt32
        /// `expires_at` of the frame: after this the server would reject it as expired, so the queue drops it too.
        public let expiresAt: UInt32
        public var attempts: Int
        /// Unix seconds before which the entry must not be retried.
        public var nextAttemptAt: UInt32
        /// Last failure label, for the status line only (never sent anywhere).
        public var lastError: String?

        public init(
            id: String,
            frameHex: String,
            kind: Kind,
            isOwn: Bool,
            createdAt: UInt32,
            expiresAt: UInt32,
            attempts: Int = 0,
            nextAttemptAt: UInt32 = 0,
            lastError: String? = nil
        ) {
            self.id = id
            self.frameHex = frameHex
            self.kind = kind
            self.isOwn = isOwn
            self.createdAt = createdAt
            self.expiresAt = expiresAt
            self.attempts = attempts
            self.nextAttemptAt = nextAttemptAt
            self.lastError = lastError
        }

        /// The bytes to post. `nil` if the stored hex is corrupt (then the entry is dropped, never posted).
        public var frameData: Data? { Data(hexString: frameHex) }
    }

    /// §11 degradation: exponential backoff `min(900, 30·2^(n−1))` seconds for the n-th failure.
    public static let backoffBaseSec: UInt32 = 30
    public static let backoffCapSec: UInt32 = 900
    /// §11: at most 50 queued frames; the oldest is dropped when full.
    public static let maxEntries = 50
    /// Slack after `expires_at` before pruning (matches the LOW-6 store's own prune slack).
    public static let pruneSlackSec: UInt32 = 600

    public private(set) var entries: [Entry] = []
    /// `nil` = RAM only (tests); the app passes a file URL in Application Support.
    public let fileURL: URL?

    public init(entries: [Entry] = [], fileURL: URL? = nil) {
        self.fileURL = fileURL
        self.entries = fileURL.map { Self.load(fileURL: $0) } ?? entries
    }

    public var count: Int { entries.count }

    public func entry(id: String) -> Entry? { entries.first { $0.id == id } }

    /// `min(900, 30·2^(n−1))`, no jitter, so the state machine is testable. `failureCount` counts failures so far.
    public static func backoffSeconds(failureCount: Int) -> UInt32 {
        guard failureCount > 0 else { return 0 }
        var delay = backoffBaseSec
        var remaining = failureCount - 1
        while remaining > 0 && delay < backoffCapSec {
            delay = min(backoffCapSec, delay &* 2)
            remaining -= 1
        }
        return min(backoffCapSec, delay)
    }

    /// Adds a frame. Returns `false` when the same `msg_id` is already queued (nothing to do). When the queue is at
    /// `maxEntries` the oldest entry is dropped to make room, so the newest reports always win.
    @discardableResult
    public mutating func enqueue(
        id: String,
        frameHex: String,
        kind: Kind,
        isOwn: Bool,
        createdAt: UInt32,
        expiresAt: UInt32
    ) -> Bool {
        guard !entries.contains(where: { $0.id == id }) else { return false }
        if entries.count >= Self.maxEntries {
            let oldest = entries.enumerated().min { lhs, rhs in
                if lhs.element.createdAt != rhs.element.createdAt {
                    return lhs.element.createdAt < rhs.element.createdAt
                }
                return lhs.element.id < rhs.element.id
            }
            if let oldest { entries.remove(at: oldest.offset) }
        }
        entries.append(Entry(
            id: id, frameHex: frameHex, kind: kind, isOwn: isOwn, createdAt: createdAt, expiresAt: expiresAt
        ))
        return true
    }

    /// Entries that may be sent at `now` (backoff elapsed), oldest first.
    public func dueEntries(now: UInt32) -> [Entry] {
        entries.filter { $0.nextAttemptAt <= now }.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
    }

    /// Keeps the entry and schedules it on the ladder. A permanent rejection is dropped by the caller instead.
    public mutating func recordFailure(id: String, now: UInt32, error: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].attempts += 1
        entries[index].lastError = error
        entries[index].nextAttemptAt = now &+ Self.backoffSeconds(failureCount: entries[index].attempts)
    }

    /// The server has it (or it can never be accepted): stop retrying.
    @discardableResult
    public mutating func remove(id: String) -> Bool {
        let before = entries.count
        entries.removeAll { $0.id == id }
        return entries.count != before
    }

    /// Drops frames that expired (the server answers `400 expired` for them, so there is nothing to gain).
    public mutating func prune(now: UInt32) {
        entries.removeAll { entry in
            now > entry.expiresAt && now - entry.expiresAt > Self.pruneSlackSec
        }
    }

    /// Consent withdrawn: forget everything queued, unsent.
    public mutating func removeAll() {
        entries.removeAll()
    }

    // MARK: - Persistence (one small JSON file, atomic write, never on the BLE queue)

    public func save() {
        guard let fileURL else { return }
        Self.write(entries, to: fileURL)
    }

    /// Same durability as `save()`, without blocking the caller: the BLE receive path uses this, so a ≤50-entry
    /// atomic write never sits inside a CoreBluetooth callback. The snapshot is taken now, the write happens on the
    /// outbox's own utility queue (serial, so the last write always wins and no reader sees a partial file).
    public func saveOffMain() {
        guard let fileURL else { return }
        let snapshot = entries
        Self.writeQueue.async { Self.write(snapshot, to: fileURL) }
    }

    private static let writeQueue = DispatchQueue(
        label: "org.linkup.deviceframeoutbox.write.v1",
        qos: .utility
    )

    private static func write(_ entries: [Entry], to fileURL: URL) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: .atomic)
    }

    static func load(fileURL: URL) -> [Entry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }
}

// MARK: - §5.3 `?since=` cursor + id dedup

/// Client state of `GET /device/v1/announcements?since=<unix>`.
///
/// `since` is the **server's** clock (`server_time` from the response), never the device's: the server filters
/// `created_at >= since`, so a phone whose clock runs fast would otherwise skip every new announcement for good.
/// A publish that lands while a request is in flight is re-fetched next round, and the seen-id set makes that repeat
/// a no-op. Both rules together are the "?since dedup" the task asks for.
public struct OrganizerAnnouncementCursor: Codable, Equatable, Sendable {
    public private(set) var since: UInt32
    public private(set) var seenIds: [String]
    /// Bounded so the state file cannot grow forever.
    public static let maxSeenIds = 512

    public init(since: UInt32 = 0, seenIds: [String] = []) {
        self.since = since
        self.seenIds = Array(seenIds.suffix(Self.maxSeenIds))
    }

    /// Query parameter for the next poll.
    public var requestSince: UInt32 { since }

    /// Moves the cursor forward only (a clock that went backwards must not skip announcements).
    public mutating func advanceSince(_ timestamp: UInt32) {
        if timestamp > since { since = timestamp }
    }

    public func shouldIngest(id: String) -> Bool { !seenIds.contains(id) }

    /// Marks an announcement as handled. Returns `false` when it was already known (dedup hit).
    @discardableResult
    public mutating func markSeen(id: String) -> Bool {
        guard shouldIngest(id: id) else { return false }
        seenIds.append(id)
        if seenIds.count > Self.maxSeenIds {
            seenIds.removeFirst(seenIds.count - Self.maxSeenIds)
        }
        return true
    }

    public func encoded() -> Data? { try? JSONEncoder().encode(self) }

    public static func decode(_ data: Data?) -> OrganizerAnnouncementCursor {
        guard let data, let state = try? JSONDecoder().decode(OrganizerAnnouncementCursor.self, from: data) else {
            return OrganizerAnnouncementCursor()
        }
        return state
    }
}
