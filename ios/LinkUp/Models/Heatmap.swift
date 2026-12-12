import Foundation

// HEAT-2 (1212a965): crowd heatmap client, iOS port of core/heatmap/heatmap.mjs (docs/spec/HEAT.md):
// fixed zones + GPS attribution (§2), the client snapshot store (§5.5) and the uplink gating (§2, §3).

// MARK: - Zones (§2, fixtures/map/heat_zones.json)

public struct HeatZone: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let slug: String
    public let name: String
    public let category: String
    /// `[lon, lat]`.
    public let center: [Double]
    /// GeoJSON-style rings of `[lon, lat]`; ring 0 is the outer ring, the rest are holes.
    public let polygon: [[[Double]]]
    /// Stage name for zones that match an organizer STAGE_UPDATE (zones 0–1).
    public let stage: String?
}

public struct HeatZonesDocument: Codable, Equatable, Sendable {
    public let heatZonesV: Int
    public let zoneCount: Int
    public let zones: [HeatZone]

    enum CodingKeys: String, CodingKey {
        case heatZonesV = "heat_zones_v"
        case zoneCount = "zone_count"
        case zones
    }

    /// Parses and checks the same invariants as `validateHeatZonesDoc` (ids 0…N−1, N in 1…64, closed rings).
    public static func decode(_ data: Data) -> HeatZonesDocument? {
        guard let doc = try? JSONDecoder().decode(HeatZonesDocument.self, from: data),
              doc.heatZonesV == 1,
              (HeatConstants.minZones...HeatConstants.maxZones).contains(doc.zones.count),
              doc.zoneCount == doc.zones.count else { return nil }
        for (i, zone) in doc.zones.enumerated() {
            guard zone.id == i, let ring = zone.polygon.first, ring.count >= 4,
                  let first = ring.first, let last = ring.last, first.count == 2, last.count == 2,
                  abs(first[0] - last[0]) <= 1e-9, abs(first[1] - last[1]) <= 1e-9 else { return nil }
        }
        return doc
    }

    /// `heat_zones.json`, copied into the app bundle from fixtures/map by the build (ios/project.yml).
    public static func loadBundled(bundle: Bundle = .main) -> HeatZonesDocument? {
        guard let url = bundle.url(forResource: "heat_zones", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }
}

// MARK: - GPS attribution (§2 "Client attribution rules" 3–4)

public enum HeatZoneAttribution {
    public enum Rejection: String, Error, Equatable, Sendable {
        case missingFix = "missing_fix"
        case invalidTimestamp = "invalid_timestamp"
        case staleFix = "stale_fix"
        case lowAccuracy = "low_accuracy"
        case outsideZones = "outside_zones"
    }

    /// Fix age 0…120 s, accuracy in (0, 30] m, then the first zone (ascending id) containing the point,
    /// boundary inclusive. Same results as `attributeZone`.
    public static func attribute(
        zones: [HeatZone],
        lat: Double,
        lon: Double,
        accuracyM: Double,
        fixTimestampSec: Double,
        nowSec: Double
    ) -> Result<Int, Rejection> {
        guard lat.isFinite, lon.isFinite else { return .failure(.missingFix) }
        guard fixTimestampSec.isFinite, nowSec.isFinite else { return .failure(.invalidTimestamp) }
        let age = nowSec - fixTimestampSec
        guard age >= 0, age <= HeatConstants.maxFixAgeSec else { return .failure(.staleFix) }
        guard accuracyM.isFinite, accuracyM > 0, accuracyM <= HeatConstants.maxAccuracyM else {
            return .failure(.lowAccuracy)
        }
        for zone in zones where pointInPolygon(lon: lon, lat: lat, polygon: zone.polygon) {
            return .success(zone.id)
        }
        return .failure(.outsideZones)
    }

    static func pointInPolygon(lon: Double, lat: Double, polygon: [[[Double]]]) -> Bool {
        guard let outer = polygon.first, pointInRing(lon: lon, lat: lat, ring: outer) else { return false }
        for hole in polygon.dropFirst() where pointInRing(lon: lon, lat: lat, ring: hole) {
            return false
        }
        return true
    }

    /// Ray casting with an inclusive boundary check (vertices are `[lon, lat]`).
    static func pointInRing(lon: Double, lat: Double, ring: [[Double]]) -> Bool {
        var inside = false
        var j = ring.count - 1
        for i in ring.indices {
            let xi = ring[i][0], yi = ring[i][1]
            let xj = ring[j][0], yj = ring[j][1]
            if pointOnSegment(px: lon, py: lat, ax: xi, ay: yi, bx: xj, by: yj) { return true }
            if (yi > lat) != (yj > lat), lon < (xj - xi) * (lat - yi) / (yj - yi) + xi {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    /// Mirrors heatmap.mjs after the closed-ring fix (0cfb093): a zero-length segment (ring[n−1] → ring[0]
    /// of a closed ring) only contains its own vertex.
    static func pointOnSegment(px: Double, py: Double, ax: Double, ay: Double, bx: Double, by: Double) -> Bool {
        let eps = 1e-12
        let dx = bx - ax
        let dy = by - ay
        let lenSq = dx * dx + dy * dy
        if lenSq <= eps * eps {
            return abs(px - ax) <= eps && abs(py - ay) <= eps
        }
        let cross = (py - ay) * dx - (px - ax) * dy
        if abs(cross) > eps * lenSq.squareRoot() { return false }
        let dot = (px - ax) * dx + (py - ay) * dy
        if dot < -eps { return false }
        return dot <= lenSq + eps
    }
}

// MARK: - Client snapshot store (§5.5, HeatmapClientStore)

public struct HeatmapClientStore: Equatable, Sendable {
    public enum ApplyResult: Equatable, Sendable {
        case applied(HeatmapSnapshot)
        case notNewer(HeatmapSnapshot)
        case rejected(HeatmapDecodeError)
    }

    public enum Source: String, Equatable, Sendable {
        case organizer
        case heatmap
        case unknown
        case expired
    }

    public struct EffectiveLevel: Equatable, Sendable {
        public let level: UInt8?
        public let source: Source
        public let updatedAt: UInt32?
    }

    public private(set) var latestSnapshot: HeatmapSnapshot?
    /// zone id → organizer level from a local STAGE_UPDATE.
    public private(set) var localOrganizerLevels: [Int: (level: UInt8, updatedAt: UInt32)] = [:]

    public init() {}

    /// Applies a frame (BLE or GET /heatmap) only if it verifies, is not future-dated or expired, and is
    /// strictly newer than the current snapshot.
    public mutating func apply(rawFrame: Data, keyStore: OrganizerKeyStore, nowSec: UInt64) -> ApplyResult {
        switch HeatmapCodec.decode(rawFrame: rawFrame, keyStore: keyStore, nowSec: nowSec) {
        case let .failure(error):
            return .rejected(error)
        case let .success(snapshot):
            if let latest = latestSnapshot, snapshot.snapshotAt <= latest.snapshotAt {
                return .notNewer(snapshot)
            }
            latestSnapshot = snapshot
            return .applied(snapshot)
        }
    }

    public mutating func recordOrganizerStageLevel(zoneId: Int, level: UInt8, updatedAt: UInt32) {
        if let previous = localOrganizerLevels[zoneId], updatedAt < previous.updatedAt { return }
        localOrganizerLevels[zoneId] = (level, updatedAt)
    }

    /// Fresh organizer level (< 15 min, not beyond +60 s skew) wins; then the snapshot while not expired.
    public func effectiveLevel(zoneId: Int, nowSec: UInt64) -> EffectiveLevel {
        if let org = localOrganizerLevels[zoneId],
           UInt64(org.updatedAt) <= nowSec + HeatConstants.maxClockSkewSec,
           nowSec < UInt64(org.updatedAt) + HeatConstants.organizerFreshSec {
            return EffectiveLevel(level: org.level, source: .organizer, updatedAt: org.updatedAt)
        }
        guard let snapshot = latestSnapshot else { return EffectiveLevel(level: nil, source: .unknown, updatedAt: nil) }
        if nowSec > snapshot.expiresAt {
            return EffectiveLevel(level: nil, source: .expired, updatedAt: snapshot.snapshotAt)
        }
        guard zoneId >= 0, zoneId < snapshot.zoneCount else {
            return EffectiveLevel(level: nil, source: .unknown, updatedAt: nil)
        }
        let level = snapshot.levels[zoneId]
        return EffectiveLevel(level: level, source: level == nil ? .unknown : .heatmap, updatedAt: snapshot.snapshotAt)
    }

    public static func == (lhs: HeatmapClientStore, rhs: HeatmapClientStore) -> Bool {
        lhs.latestSnapshot == rhs.latestSnapshot
            && lhs.localOrganizerLevels.mapValues { [Int($0.level), Int($0.updatedAt)] }
            == rhs.localOrganizerLevels.mapValues { [Int($0.level), Int($0.updatedAt)] }
    }
}

// MARK: - Uplink gating (§2 rules 1–4, §3.1, §3.3)

public enum HeatmapUplinkRules {
    /// What a phone may send: zone, CrowdScale level, coarse people bucket, end of its CAL-1 window.
    public struct Plan: Equatable, Sendable {
        public let zoneId: UInt8
        public let level: UInt8
        public let peopleRangeBucket: UInt8
        public let windowEnd: UInt32
    }

    public enum Blocked: String, Error, Equatable, Sendable {
        case sharingOff = "sharing_off"
        case noCrowdReading = "no_crowd_reading"
        case noFix = "no_fix"
        case rateLimited = "rate_limited"
        case staleFix = "stale_fix"
        case lowAccuracy = "low_accuracy"
        case outsideZones = "outside_zones"
    }

    public struct Fix: Equatable, Sendable {
        public let lat: Double
        public let lon: Double
        public let accuracyM: Double
        public let timestampSec: Double

        public init(lat: Double, lon: Double, accuracyM: Double, timestampSec: Double) {
            self.lat = lat
            self.lon = lon
            self.accuracyM = accuracyM
            self.timestampSec = timestampSec
        }
    }

    /// CrowdScale bucket of a people estimate (`levelForPeople`): < 25, 25–99, 100–299, 300–999, 1000+.
    public static func level(forPeople people: Double) -> UInt8? {
        guard people.isFinite, people >= 0 else { return nil }
        switch people {
        case ..<25: return 0
        case ..<100: return 1
        case ..<300: return 2
        case ..<1000: return 3
        default: return 4
        }
    }

    /// `people_range_bucket` from the CAL-1 range midpoint, 255 without a range.
    public static func peopleRangeBucket(for display: CrowdDisplay) -> UInt8 {
        guard case let .range(_, low, high, _) = display else { return HeatConstants.bucketUnknown }
        return level(forPeople: Double(low + high) / 2) ?? HeatConstants.bucketUnknown
    }

    /// Client throttle: same rule as the server (`|now − last| < 60` → wait).
    public static func canUpload(lastUploadAt: UInt64?, nowSec: UInt64) -> Bool {
        guard let last = lastUploadAt else { return true }
        let delta = nowSec > last ? nowSec - last : last - nowSec
        return delta >= HeatConstants.rateLimitSec
    }

    /// All §2 conditions, in order: toggle ON, CAL-1 valid (scan ≥ 30 s and ≥ 5 devices, i.e. a range is
    /// shown) with a CAL-3 level, a fix, the 60 s throttle, then fix age / accuracy / zone.
    public static func plan(
        sharingEnabled: Bool,
        crowd: CrowdDisplay,
        crowdLevel: Int?,
        fix: Fix?,
        zones: [HeatZone],
        lastUploadAt: UInt64?,
        nowSec: UInt64
    ) -> Result<Plan, Blocked> {
        guard sharingEnabled else { return .failure(.sharingOff) }
        guard crowd.text != nil, let crowdLevel else { return .failure(.noCrowdReading) }
        guard let fix else { return .failure(.noFix) }
        guard canUpload(lastUploadAt: lastUploadAt, nowSec: nowSec) else { return .failure(.rateLimited) }
        let zoneId: Int
        switch HeatZoneAttribution.attribute(
            zones: zones, lat: fix.lat, lon: fix.lon, accuracyM: fix.accuracyM,
            fixTimestampSec: fix.timestampSec, nowSec: Double(nowSec)
        ) {
        case let .success(id): zoneId = id
        case .failure(.staleFix), .failure(.invalidTimestamp): return .failure(.staleFix)
        case .failure(.lowAccuracy): return .failure(.lowAccuracy)
        case .failure(.missingFix): return .failure(.noFix)
        case .failure(.outsideZones): return .failure(.outsideZones)
        }
        return .success(Plan(
            zoneId: UInt8(zoneId),
            level: UInt8(CrowdScale.clampedLevel(crowdLevel)),
            peopleRangeBucket: peopleRangeBucket(for: crowd),
            windowEnd: UInt32(clamping: nowSec)
        ))
    }
}

// MARK: - Map layer rows

/// One zone of the heatmap layer: level 0…4, or nil (unknown, drawn gray).
public struct HeatmapZoneLevel: Equatable, Identifiable, Sendable {
    public let id: Int
    public let level: UInt8?
    public let source: HeatmapClientStore.Source
}
