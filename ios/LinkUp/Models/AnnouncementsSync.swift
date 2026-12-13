import Foundation

// ANNOUNCE-IOS (4a890f62): the device announcement fetch — `GET /device/v1/announcements?since=`
// (docs/ops/ORGANIZER-PLATFORM.md §5.3).
//
// The desk's rows are already signed `BCAST` frames (`frame_hex`, key_id 1..8), so nothing new is decoded here:
// `frame_hex` goes through `LinkUpFrame.decode` + `OrganizerKeyStore.verify` + the same expiry rule the BLE path
// applies, and only a frame that passes is handed to `AppState.handleIncomingRawFrame` — the one receive path.
// The DTO's `title`/`body` are never rendered (§5.3: "the authoritative value is inside the frame"), which is
// also why the live desk's `title: null` rows are harmless.
//
// ANNOUNCE-TRUST-FETCH split: `AnnouncementsSyncSettings`, `AnnouncementAudience`, `AnnouncementDTO` and
// `VerifiedAnnouncement` (the verification gate) moved to Models/AnnouncementVerification.swift, which has no
// SwiftUI/CoreBluetooth dependency and is therefore executable on Linux. What remains here is the transport side:
// the `?since=` cursor, the `?zone=` query (needs `HeatZone`), the envelope and the URLSession seam.

// MARK: - `?since=` cursor (§5.3 `server_time`)

/// The cursor is the **server's** clock (`server_time`), never the phone's: a handset with a wrong clock can
/// neither skip an announcement nor replay one. It only ever moves forward, so a server restart or a second node
/// answering a smaller `server_time` cannot make the client walk backwards.
public enum AnnouncementsCursor {
    public static func next(current: UInt64?, serverTime: UInt64) -> UInt64 {
        guard let current else { return serverTime }
        return max(current, serverTime)
    }

    public static func isDue(last: UInt64?, now: UInt64) -> Bool {
        guard let last else { return true }
        // Symmetric, so a clock set back by more than the interval does not block the fetch until it catches up.
        return (now > last ? now - last : last - now) >= AnnouncementsSyncSettings.fetchIntervalSec
    }
}

// MARK: - Query (§5.3 audience zone scoping)

public enum AnnouncementsQuery {
    /// Query items for `GET /device/v1/announcements`. `since` only exists once a cursor exists (§5.3: without it
    /// the server answers its newest 20). `zone` names the zone the reader is standing in; it is **omitted** when
    /// unknown, which the server reads as "no zone filter" — a zone is never invented locally.
    public static func items(since: UInt64?, zones: [Int]) -> [URLQueryItem] {
        var items: [URLQueryItem] = []
        if let since {
            items.append(URLQueryItem(name: "since", value: String(since)))
        }
        let wanted = orderedUnique(zones)
        if !wanted.isEmpty {
            items.append(URLQueryItem(name: "zone", value: wanted.map(String.init).joined(separator: ",")))
        }
        return items
    }

    /// Zone ids whose polygon contains the reader's fix (`heat_zones.json`, HEAT §2), ascending. No fix, a
    /// non-finite coordinate or a point outside every zone → no zone named.
    public static func zoneIds(lat: Double?, lon: Double?, zones: [HeatZone]) -> [Int] {
        guard let lat, let lon, lat.isFinite, lon.isFinite else { return [] }
        let inside = zones
            .filter { HeatZoneAttribution.pointInPolygon(lon: lon, lat: lat, polygon: $0.polygon) }
            .map(\.id)
        return orderedUnique(inside)
    }

    private static func orderedUnique(_ values: [Int]) -> [Int] {
        var seen = Set<Int>()
        var out: [Int] = []
        for value in values where value >= 0 && seen.insert(value).inserted {
            out.append(value)
        }
        return out
    }
}

// MARK: - Response envelope (§5.3)

/// `200` body of `GET /device/v1/announcements`. The row type, the audience rule and the verification gate live in
/// Models/AnnouncementVerification.swift (pure, so they run off-device); this file keeps the transport side.
public struct AnnouncementsResponse: Codable, Equatable, Sendable {
    public let serverTime: UInt64
    public let announcements: [AnnouncementDTO]

    enum CodingKeys: String, CodingKey {
        case serverTime = "server_time"
        case announcements
    }

    public init(serverTime: UInt64, announcements: [AnnouncementDTO]) {
        self.serverTime = serverTime
        self.announcements = announcements
    }

    /// Shape gate: a body without a usable `server_time` cannot advance the cursor, so it is not usable at all.
    public static func parse(_ data: Data) -> AnnouncementsResponse? {
        guard let response = try? JSONDecoder().decode(AnnouncementsResponse.self, from: data),
              response.serverTime > 0 else { return nil }
        return response
    }
}

// MARK: - Transport seam

public protocol AnnouncementsSyncService: AnyObject {
    /// `GET /device/v1/announcements?since=&zone=`. nil when the deployment has no device surface (404).
    func fetchAnnouncements(since: UInt64?, zones: [Int]) async throws -> AnnouncementsResponse?
}

/// In-memory service for tests: records what was asked and answers a preset body.
public final class MockAnnouncementsSyncService: AnnouncementsSyncService {
    public private(set) var requestedSince: [UInt64?] = []
    public private(set) var requestedZones: [[Int]] = []
    public var response: AnnouncementsResponse?
    public var error: Error?
    public private(set) var fetchCount = 0

    public init() {}

    public func fetchAnnouncements(since: UInt64?, zones: [Int]) async throws -> AnnouncementsResponse? {
        fetchCount += 1
        requestedSince.append(since)
        requestedZones.append(zones)
        if let error { throw error }
        return response
    }
}
