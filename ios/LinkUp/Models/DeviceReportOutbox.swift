import Foundation

// ORG-IOS (task f0ff4363, ruling 4bbac11d): the offline outbox that mirrors the LOW-6 `REPORT`/`VOTE` frames this
// phone already builds for BLE to `POST /device/v1/frames`.
//
// Contract points this file implements:
// - the queue holds *frames*, not a second report model: one entry per LOW-6 `msg_id`, carrying the exact signed
//   frame hex, so the server decodes it with `core/reports/report.mjs` (never a second decoder);
// - idempotent ids: a resend reuses the same `msg_id`, so a duplicate delivery is deduped server-side;
// - offline queue with backoff: entries survive a relaunch and are retried with a growing delay;
// - nothing here touches BLE: the queue is plain value types plus a small JSON file, and the sender
//   (`AppState.processDeviceOutbox`) runs on a `Task`, never on the BLE queue.

public struct DeviceReportOutbox: Equatable {
    /// Which LOW-6 frame this entry carries. Only the two phone-originated kinds are mirrored online; an
    /// organizer-signed RESOLVE belongs to the desk, not to the phones.
    public enum Kind: String, Codable, Equatable, Sendable {
        case report
        case vote
    }

    public struct Entry: Codable, Equatable, Sendable {
        /// Idempotency key: the LOW-6 `msg_id` of the frame, hex. One entry per id, reused on every resend.
        public let id: String
        /// The exact signed frame bytes, hex — `POST /device/v1/frames`'s `frame` field, byte-for-byte.
        public let frameHex: String
        public let kind: Kind
        /// When the phone created the frame (`created_at`).
        public let createdAt: UInt32
        /// `expires_at` of the frame: after this the server would drop it as expired, so the queue does too.
        public let expiresAt: UInt32
        public var attempts: Int
        /// Unix seconds before which the entry must not be retried.
        public var nextAttemptAt: UInt32
        /// Last failure, for the status line only (never sent anywhere).
        public var lastError: String?

        public init(
            id: String,
            frameHex: String,
            kind: Kind,
            createdAt: UInt32,
            expiresAt: UInt32,
            attempts: Int = 0,
            nextAttemptAt: UInt32 = 0,
            lastError: String? = nil
        ) {
            self.id = id
            self.frameHex = frameHex
            self.kind = kind
            self.createdAt = createdAt
            self.expiresAt = expiresAt
            self.attempts = attempts
            self.nextAttemptAt = nextAttemptAt
            self.lastError = lastError
        }

        /// The bytes to post. `nil` if the stored hex is corrupt (then the entry is dropped, never posted).
        public var frameData: Data? { Data(hexString: frameHex) }
    }

    /// Backoff ladder in seconds: 5 s, 15 s, 1 min, 5 min, then 15 min. Deterministic (no jitter) so the state
    /// machine is testable; the sender adds nothing on top.
    public static let backoffLadder: [UInt32] = [5, 15, 60, 300, 900]
    /// Hard cap on queued entries: a phone offline for days must not grow an unbounded file.
    public static let maxEntries = 100
    /// Slack after `expires_at` before an entry is pruned (matches the LOW-6 store's own prune slack).
    public static let pruneSlackSec: UInt32 = 600

    public private(set) var entries: [Entry] = []
    /// `nil` = RAM only (tests); the app passes a file URL in Application Support.
    public let fileURL: URL?

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        entries = Self.load(fileURL: fileURL)
    }

    public var count: Int { entries.count }

    public func entry(id: String) -> Entry? { entries.first { $0.id == id } }

    /// Adds a frame to the queue. Returns `false` when the same idempotency key is already queued (the same frame
    /// produced twice) or the queue is full. The caller persists with `save()`.
    @discardableResult
    public mutating func enqueue(
        id: String,
        frameHex: String,
        kind: Kind,
        createdAt: UInt32,
        expiresAt: UInt32
    ) -> Bool {
        guard !entries.contains(where: { $0.id == id }) else { return false }
        guard entries.count < Self.maxEntries else { return false }
        entries.append(Entry(
            id: id, frameHex: frameHex, kind: kind, createdAt: createdAt, expiresAt: expiresAt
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

    /// Backoff for the next attempt after `failureCount` failures.
    public static func backoffSeconds(failureCount: Int) -> UInt32 {
        guard failureCount > 0 else { return 0 }
        let index = min(failureCount - 1, backoffLadder.count - 1)
        return backoffLadder[index]
    }

    /// The entry stays queued and is retried after the backoff, so an offline phone keeps everything.
    public mutating func recordFailure(id: String, now: UInt32, error: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].attempts += 1
        entries[index].lastError = error
        entries[index].nextAttemptAt = now &+ Self.backoffSeconds(failureCount: entries[index].attempts)
    }

    /// The server has it (or rejected it permanently): stop retrying.
    @discardableResult
    public mutating func remove(id: String) -> Bool {
        let before = entries.count
        entries.removeAll { $0.id == id }
        return entries.count != before
    }

    /// Drops entries whose frame has expired (the server would drop them as expired too, LOW-6 §6.1).
    public mutating func prune(now: UInt32) {
        entries.removeAll { entry in
            now > entry.expiresAt && now - entry.expiresAt > Self.pruneSlackSec
        }
    }

    /// Consent withdrawn: forget everything queued, unsent.
    public mutating func removeAll() {
        entries.removeAll()
    }

    // MARK: - Persistence (small JSON file, atomic write, never on the BLE queue)

    public func save() {
        guard let fileURL else { return }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: .atomic)
    }

    static func load(fileURL: URL?) -> [Entry] {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }
}

// MARK: - Announcements: `since` cursor + id dedup

/// Client state of `GET /device/v1/announcements?since=<ts>`.
///
/// `since` is the Unix time the last successful poll *started*: using the start time (not the end) means an
/// announcement published while the request was in flight is fetched again next round, and the id set makes that
/// repeat a no-op. Both rules together are the "since dedup" the task asks for.
public struct OrganizerAnnouncementSyncState: Codable, Equatable, Sendable {
    public private(set) var since: UInt32
    public private(set) var seenIds: [String]
    /// Bounded so the state file cannot grow forever (the contract keeps announcements until `expires_ts`).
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

    /// Persisted as JSON in `UserDefaults` by `AppState` (small, and read on launch only).
    public func encoded() -> Data? { try? JSONEncoder().encode(self) }

    public static func decode(_ data: Data?) -> OrganizerAnnouncementSyncState {
        guard let data, let state = try? JSONDecoder().decode(OrganizerAnnouncementSyncState.self, from: data) else {
            return OrganizerAnnouncementSyncState()
        }
        return state
    }
}
