import Foundation

// HEAT-GRID v2 (docs/spec/HEAT-GRID.md, reference core/heatmap/grid.mjs, vectors
// core/heatmap/traces/heatgrid_vectors.json): the crowd heatmap as a global ~50 m grid instead of the 32 fixed
// Nibiru zones, so "how busy is it here" works at every venue.
//
// Pure port (Foundation only, no CryptoKit, no app types) so it compiles standalone in the vector harness:
// cell ids, half-open boxes, the v2 payload encoder/decoder, `lookupCell`, `aggregateCells` (vector replay only —
// the phone never aggregates) and the 63-byte `POST /grid` signature preimage (§4.1).
//
// Cell ids are pure integer arithmetic on micro-degrees — no projection, no trigonometry — so iOS, Android, Node
// and the server produce bit-identical ids:
//
//   latCell = floor(latE6 / 450)
//   lonCell = floor(lonE6 / 450)
//   cellId  = (latCell + 200_000) * 800_000 + (lonCell + 400_000)
//
// The domain is HALF-OPEN (`[-90e6, +90e6)` × `[-180e6, +180e6)`): a fix exactly on a shared edge belongs to the
// north/east cell, and the last box ends exactly at the excluded edge of the world. Error messages are the
// reference strings (the vectors compare them verbatim).

public enum HeatGrid {
    // MARK: - Constants (`GRID` in grid.mjs, `constants` in the vectors)

    /// v2 payload version byte; v1 frames keep 0x01 and a v2 reader rejects them (`wrong_version`).
    public static let payloadVersion = 2
    /// BCAST kind HEATMAP, the same byte as v1 (`HEAT_CONSTANTS.kindHeatmap`).
    public static let kindHeatmap = 0x06
    /// Cell edge in micro-degrees: 450 µ° = 0.00045° ≈ 50.09 m of latitude.
    public static let microDegPerCell: Int64 = 450
    public static let latCellMin: Int64 = -200_000
    public static let latCellMax: Int64 = 199_999
    public static let lonCellMin: Int64 = -400_000
    public static let lonCellMax: Int64 = 399_999
    /// Packing radix: exactly the number of longitude cells, so ids are dense and order-stable.
    public static let lonSpan: Int64 = 800_000
    public static let cellIdScheme = 1
    /// Privacy floor, shared with v1: a published level needs at least 3 distinct installs.
    public static let minReporters = 3
    public static let windowSec: Int64 = 180
    public static let organizerFreshSec: Int64 = 900
    public static let organizerFutureSkewSec: Int64 = 60
    public static let maxCellsPerPayload = 16
    public static let payloadHeaderLen = 8
    public static let cellRecordLen = 6
    public static let maxLevel = 4
    /// Reader-only "no level" sentinel (high nibble); a v2 encoder never writes it.
    public static let noLevel = 0x0F
    /// Reporter-count buckets of the low nibble: 3, 4, 5, 6, 7, 8, 9, 10+.
    public static let reporterBuckets = [3, 4, 5, 6, 7, 8, 9, 10]
    /// v1 Sybil guard reused by `aggregateCells` (`HEAT_CONSTANTS` in heatmap.mjs).
    static let maxReportersPerPrefix = 2
    static let minDistinctPrefixes = 2

    // MARK: - Types

    /// A thrown refusal; `message` is the reference error string.
    public struct GridError: Error, Equatable, CustomStringConvertible, Sendable {
        public let message: String
        public var description: String { message }
    }

    public struct Cell: Equatable, Sendable {
        public let latCell: Int64
        public let lonCell: Int64
        public let cellId: Int64
    }

    /// Half-open box in micro-degrees: a fix at `maxLatE6` / `maxLonE6` is NOT in this cell.
    public struct Bbox: Equatable, Sendable {
        public let latCell: Int64
        public let lonCell: Int64
        public let minLatE6: Int64
        public let maxLatE6: Int64
        public let minLonE6: Int64
        public let maxLonE6: Int64
        public let centerLat: Double
        public let centerLon: Double
    }

    public struct CellSize: Equatable, Sendable {
        public let latM: Double
        public let lonM: Double
    }

    /// One cell record as on the wire. `level` is nil only for the reader's 0x0F sentinel (never encoded).
    public struct PayloadCell: Equatable, Hashable, Sendable {
        public let cellId: Int64
        public let level: Int?
        public let reporterBucket: Int

        public init(cellId: Int64, level: Int?, reporterBucket: Int) {
            self.cellId = cellId
            self.level = level
            self.reporterBucket = reporterBucket
        }
    }

    /// Named reader rejections (`decodeGridPayload` reasons, group `payloadRejects`).
    public enum RejectReason: String, Error, Equatable, Sendable {
        case tooShort = "too_short"
        case keyIdZero = "key_id_zero"
        case keyIdRange = "key_id_range"
        case wrongKind = "wrong_kind"
        case wrongVersion = "wrong_version"
        case cellCountRange = "cell_count_range"
        case payloadLenMismatch = "payload_len_mismatch"
        case reservedBitSet = "reserved_bit_set"
        case badLevel = "bad_level"
        case badReporterBucket = "bad_reporter_bucket"
        case cellsNotAscending = "cells_not_ascending"
    }

    public struct DecodedPayload: Equatable, Sendable {
        public let keyId: Int
        public let snapshotAt: UInt32
        public let cells: [PayloadCell]
    }

    // MARK: - Cell ids (§2)

    /// JS `Math.floor(a / b)` for the negative half of the planet (b > 0).
    private static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b
        return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
    }

    /// JS-style number text for the reference messages: integers without a fraction, `NaN`, `Infinity`.
    static func jsNumber(_ v: Double) -> String {
        if v.isNaN { return "NaN" }
        if v.isInfinite { return v < 0 ? "-Infinity" : "Infinity" }
        if v == v.rounded(.towardZero), abs(v) < 9.007_199_254_740_992e15 { return String(Int64(v)) }
        return String(v)
    }

    /// The cell a fix falls in. Throws outside the half-open domain (never wraps into a neighbouring cell).
    public static func cellOf(latE6: Int64, lonE6: Int64) throws -> Cell {
        guard latE6 >= -90_000_000, latE6 < 90_000_000 else {
            throw GridError(message: "cellOf: latitude \(latE6) is not an integer µ° in [-90e6, 90e6)")
        }
        guard lonE6 >= -180_000_000, lonE6 < 180_000_000 else {
            throw GridError(message: "cellOf: longitude \(lonE6) is not an integer µ° in [-180e6, 180e6)")
        }
        let latCell = floorDiv(latE6, microDegPerCell)
        let lonCell = floorDiv(lonE6, microDegPerCell)
        return Cell(latCell: latCell, lonCell: lonCell, cellId: try packCell(latCell: latCell, lonCell: lonCell))
    }

    /// Same as `cellOf(latE6:lonE6:)` for a number that may not be an integer (NaN, 1.5): refused, like grid.mjs.
    public static func cellOf(latE6: Double, lonE6: Double) throws -> Cell {
        func integral(_ v: Double, limit: Double) -> Bool {
            v.isFinite && v == v.rounded(.towardZero) && v >= -limit && v < limit
        }
        guard integral(latE6, limit: 90_000_000) else {
            throw GridError(message: "cellOf: latitude \(jsNumber(latE6)) is not an integer µ° in [-90e6, 90e6)")
        }
        guard integral(lonE6, limit: 180_000_000) else {
            throw GridError(message: "cellOf: longitude \(jsNumber(lonE6)) is not an integer µ° in [-180e6, 180e6)")
        }
        return try cellOf(latE6: Int64(latE6), lonE6: Int64(lonE6))
    }

    public static func cellIdOf(latE6: Int64, lonE6: Int64) throws -> Int64 {
        try cellOf(latE6: latE6, lonE6: lonE6).cellId
    }

    /// Degrees → micro-degrees exactly like Android's `Math.round(deg * 1_000_000.0)` (half rounds up), so a
    /// fix on both platforms lands in the same cell. nil for a non-finite input.
    public static func microDegrees(_ degrees: Double) -> Int64? {
        let scaled = degrees * 1_000_000.0
        guard scaled.isFinite, abs(scaled) < 1e15 else { return nil }
        return Int64((scaled + 0.5).rounded(.down))
    }

    /// The cell of a GPS fix in degrees, or nil when it is outside the domain / not finite.
    public static func cellIdOf(latitude: Double, longitude: Double) -> Int64? {
        guard let latE6 = microDegrees(latitude), let lonE6 = microDegrees(longitude) else { return nil }
        return try? cellIdOf(latE6: latE6, lonE6: lonE6)
    }

    public static func packCell(latCell: Int64, lonCell: Int64) throws -> Int64 {
        guard latCell >= latCellMin, latCell <= latCellMax else {
            throw GridError(message: "packCell: latCell \(latCell) out of range")
        }
        guard lonCell >= lonCellMin, lonCell <= lonCellMax else {
            throw GridError(message: "packCell: lonCell \(lonCell) out of range")
        }
        return (latCell - latCellMin) * lonSpan + (lonCell - lonCellMin)
    }

    public static func unpackCell(_ cellId: Int64) throws -> Cell {
        guard cellId >= 0 else { throw GridError(message: "unpackCell: \(cellId) is not a cell id") }
        let lonOffset = cellId % lonSpan
        let latOffset = (cellId - lonOffset) / lonSpan
        let latCell = latOffset + latCellMin
        let lonCell = lonOffset + lonCellMin
        guard latCell <= latCellMax, lonCell <= lonCellMax else {
            throw GridError(message: "unpackCell: \(cellId) is out of range")
        }
        return Cell(latCell: latCell, lonCell: lonCell, cellId: cellId)
    }

    /// Half-open cell box; no clipping is ever needed because the domain itself is half-open.
    public static func cellBbox(_ cellId: Int64) throws -> Bbox {
        let cell = try unpackCell(cellId)
        let minLatE6 = cell.latCell * microDegPerCell
        let minLonE6 = cell.lonCell * microDegPerCell
        let half = Double(microDegPerCell) / 2
        return Bbox(
            latCell: cell.latCell,
            lonCell: cell.lonCell,
            minLatE6: minLatE6,
            maxLatE6: minLatE6 + microDegPerCell,
            minLonE6: minLonE6,
            maxLonE6: minLonE6 + microDegPerCell,
            centerLat: (Double(minLatE6) + half) / 1e6,
            centerLon: (Double(minLonE6) + half) / 1e6
        )
    }

    /// Rough metric size of a cell at a latitude (UI honesty about resolution only; never used for ids).
    public static func cellSizeMetersAt(latDeg: Double) -> CellSize {
        let sizeDeg = Double(microDegPerCell) / 1e6
        let latM = sizeDeg * 111_320
        let lonM = sizeDeg * 111_320 * cos(latDeg * Double.pi / 180)
        return CellSize(latM: latM, lonM: lonM)
    }

    // MARK: - v2 payload (§3)

    /// Payload v2, big-endian, 8 + 6·N bytes. Refuses everything that is not a cleared aggregate: no cells, more
    /// than 16, unsorted/duplicate ids, a level outside 0…4 (including nil and the 0x0F sentinel), a bucket outside
    /// 0…7, a key id outside 1…8, a snapshot that is not a u32.
    public static func encodeGridPayload(cells: [PayloadCell], keyId: Int = 1, snapshotAt: Int64 = 0) throws -> Data {
        guard !cells.isEmpty else { throw GridError(message: "encodeGridPayload: needs at least one cell") }
        guard cells.count <= maxCellsPerPayload else {
            throw GridError(message: "encodeGridPayload: \(cells.count) cells, max \(maxCellsPerPayload)")
        }
        guard (1...8).contains(keyId) else { throw GridError(message: "encodeGridPayload: key_id \(keyId) not in 1..8") }
        guard snapshotAt >= 0, snapshotAt <= 0xFFFF_FFFF else {
            throw GridError(message: "encodeGridPayload: snapshot_at \(snapshotAt) not a u32")
        }
        for i in cells.indices.dropFirst() where cells[i].cellId <= cells[i - 1].cellId {
            throw GridError(message: "encodeGridPayload: cells must be unique and sorted by cell id")
        }
        for c in cells {
            guard let level = c.level, (0...maxLevel).contains(level) else {
                let text = c.level.map(String.init) ?? "null"
                throw GridError(message: "encodeGridPayload: cell \(c.cellId) level \(text) not an integer in 0..\(maxLevel)")
            }
            guard (0..<reporterBuckets.count).contains(c.reporterBucket) else {
                throw GridError(message: "encodeGridPayload: cell \(c.cellId) reporterBucket \(c.reporterBucket) not an integer in 0..\(reporterBuckets.count - 1)")
            }
        }
        var out = Data(capacity: payloadHeaderLen + cellRecordLen * cells.count)
        let ts = UInt32(snapshotAt)
        out.append(contentsOf: [UInt8(keyId), UInt8(kindHeatmap), UInt8(payloadVersion)])
        out.append(contentsOf: [UInt8(ts >> 24 & 0xFF), UInt8(ts >> 16 & 0xFF), UInt8(ts >> 8 & 0xFF), UInt8(ts & 0xFF)])
        out.append(UInt8(cells.count))
        for c in cells {
            let id = UInt64(c.cellId)
            out.append(contentsOf: [
                UInt8(id >> 32 & 0xFF), UInt8(id >> 24 & 0xFF), UInt8(id >> 16 & 0xFF), UInt8(id >> 8 & 0xFF), UInt8(id & 0xFF),
            ])
            out.append(UInt8((c.level! & 0x0F) << 4 | (c.reporterBucket & 0x0F)))
        }
        return out
    }

    /// Decodes a v2 payload; every malformed field is a named rejection, in the reference order.
    public static func decodeGridPayload(_ data: Data) -> Result<DecodedPayload, RejectReason> {
        let buf = [UInt8](data)
        guard buf.count >= payloadHeaderLen else { return .failure(.tooShort) }
        guard buf[0] != 0 else { return .failure(.keyIdZero) }
        guard buf[0] <= 8 else { return .failure(.keyIdRange) }
        guard Int(buf[1]) == kindHeatmap else { return .failure(.wrongKind) }
        guard Int(buf[2]) == payloadVersion else { return .failure(.wrongVersion) }
        let snapshotAt = UInt32(buf[3]) << 24 | UInt32(buf[4]) << 16 | UInt32(buf[5]) << 8 | UInt32(buf[6])
        let count = Int(buf[7])
        guard count >= 1, count <= maxCellsPerPayload else { return .failure(.cellCountRange) }
        guard buf.count == payloadHeaderLen + cellRecordLen * count else { return .failure(.payloadLenMismatch) }
        var cells: [PayloadCell] = []
        cells.reserveCapacity(count)
        for i in 0..<count {
            let at = payloadHeaderLen + i * cellRecordLen
            guard buf[at] & 0x80 == 0 else { return .failure(.reservedBitSet) }
            var id: Int64 = 0
            for k in 0..<5 { id = id << 8 | Int64(buf[at + k]) }
            let level = Int(buf[at + 5] >> 4)
            let bucket = Int(buf[at + 5] & 0x0F)
            guard level <= maxLevel || level == noLevel else { return .failure(.badLevel) }
            guard bucket < reporterBuckets.count else { return .failure(.badReporterBucket) }
            if let last = cells.last, id <= last.cellId { return .failure(.cellsNotAscending) }
            cells.append(PayloadCell(cellId: id, level: level == noLevel ? nil : level, reporterBucket: bucket))
        }
        return .success(DecodedPayload(keyId: Int(buf[0]), snapshotAt: snapshotAt, cells: cells))
    }

    // MARK: - Aggregation and lookup (§5)

    /// One `aggregateCells` input report (server side; replayed here for the vectors).
    public struct Report: Equatable, Sendable {
        public let latE6: Int64
        public let lonE6: Int64
        public let level: Int
        public let installPubkey: String
        public let windowEnd: Int64
        public let receivedAt: Int64
        public let ipPrefix: String?

        public init(latE6: Int64, lonE6: Int64, level: Int, installPubkey: String, windowEnd: Int64,
                    receivedAt: Int64 = 0, ipPrefix: String? = nil) {
            self.latE6 = latE6
            self.lonE6 = lonE6
            self.level = level
            self.installPubkey = installPubkey
            self.windowEnd = windowEnd
            self.receivedAt = receivedAt
            self.ipPrefix = ipPrefix
        }
    }

    public struct OrganizerLevel: Equatable, Sendable {
        public let cellId: Int64
        public let level: Int
        public let updatedAt: Int64

        public init(cellId: Int64, level: Int, updatedAt: Int64) {
            self.cellId = cellId
            self.level = level
            self.updatedAt = updatedAt
        }
    }

    public enum Status: String, Equatable, Sendable {
        case ok
        case insufficient
        case noData = "no_data"
    }

    public struct AggregatedCell: Equatable, Sendable {
        public let cellId: Int64
        public let status: Status
        public let level: Int?
        public let reporters: Int
        public let reporterBucket: Int?
        public let inlierCount: Int
        public let rejectedCount: Int
        public let organizer: Bool

        public init(cellId: Int64, status: Status, level: Int?, reporters: Int, reporterBucket: Int?,
                    inlierCount: Int = 0, rejectedCount: Int = 0, organizer: Bool = false) {
            self.cellId = cellId
            self.status = status
            self.level = level
            self.reporters = reporters
            self.reporterBucket = reporterBucket
            self.inlierCount = inlierCount
            self.rejectedCount = rejectedCount
            self.organizer = organizer
        }
    }

    public struct CellLookup: Equatable, Sendable {
        public let status: Status
        public let level: Int?
        public let reporters: Int
        public let reporterBucket: Int?
    }

    static func reporterBucketOf(_ n: Int) -> Int {
        for (i, b) in reporterBuckets.enumerated() where n <= b || i == reporterBuckets.count - 1 {
            return i
        }
        return reporterBuckets.count - 1
    }

    private static func medianOfSorted(_ sorted: [Double]) -> Double {
        let n = sorted.count
        let mid = n / 2
        return n % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }

    /// v1 `aggregateLevels`: ≥ 3 values, median + MAD outlier rejection, ≥ 3 surviving inliers.
    private static func aggregateLevels(_ values: [Int]) -> (level: Int?, inliers: Int, rejected: Int) {
        guard values.count >= minReporters else { return (nil, 0, 0) }
        let sorted = values.map(Double.init).sorted()
        let m0 = medianOfSorted(sorted)
        let mad = medianOfSorted(sorted.map { abs($0 - m0) }.sorted())
        let tol = max(1.0, 2.0 * mad)
        let inliers = sorted.filter { abs($0 - m0) <= tol }
        let rejected = sorted.count - inliers.count
        guard inliers.count >= minReporters else { return (nil, inliers.count, rejected) }
        let m1 = medianOfSorted(inliers)
        return (min(maxLevel, max(0, Int((m1 + 0.5).rounded(.down)))), inliers.count, rejected)
    }

    /// v1 `aggregateReporterRecords`: IP-prefix cap (2 latest per prefix) and diversity (≥ 2 prefixes) when
    /// prefixes are known, then `aggregateLevels`. `records` is in first-seen order.
    private static func aggregateReporterRecords(_ records: [Report]) -> (level: Int?, inliers: Int, rejected: Int, sybil: Bool) {
        var filtered = records
        if records.contains(where: { $0.ipPrefix != nil }) {
            let byRecency = records.enumerated().sorted { a, b in
                if a.element.windowEnd != b.element.windowEnd { return a.element.windowEnd > b.element.windowEnd }
                if a.element.receivedAt != b.element.receivedAt { return a.element.receivedAt > b.element.receivedAt }
                return a.offset < b.offset
            }.map(\.element)
            var used: [String: Int] = [:]
            var capped: [Report] = []
            for r in byRecency {
                let prefix = r.ipPrefix ?? "__unknown__"
                let n = used[prefix] ?? 0
                if n >= maxReportersPerPrefix { continue }
                used[prefix] = n + 1
                capped.append(r)
            }
            if used.count < minDistinctPrefixes { return (nil, 0, 0, true) }
            filtered = capped
        }
        let agg = aggregateLevels(filtered.map(\.level))
        return (agg.level, agg.inliers, agg.rejected, false)
    }

    /// Server-side aggregation (§5), ported only so the `aggregation` vectors replay on iOS. A cell under the
    /// 3-distinct-install floor is `insufficient` with no level; a fresh organizer level wins outright.
    public static func aggregateCells(_ reports: [Report], now: Int64 = 0, organizer: [OrganizerLevel] = []) -> [AggregatedCell] {
        var org: [Int64: OrganizerLevel] = [:]
        for o in organizer { org[o.cellId] = o }

        // cell → (install order, install → latest report): one vote per install, first-seen order kept.
        var byCell: [Int64: (order: [String], latest: [String: Report])] = [:]
        for r in reports {
            guard let cellId = try? cellIdOf(latE6: r.latE6, lonE6: r.lonE6) else { continue }
            var entry = byCell[cellId] ?? (order: [], latest: [:])
            if let prev = entry.latest[r.installPubkey] {
                let newer = r.windowEnd > prev.windowEnd || (r.windowEnd == prev.windowEnd && r.receivedAt > prev.receivedAt)
                if newer { entry.latest[r.installPubkey] = r }
            } else {
                entry.order.append(r.installPubkey)
                entry.latest[r.installPubkey] = r
            }
            byCell[cellId] = entry
        }

        var cells: [AggregatedCell] = []
        for cellId in byCell.keys.sorted() {
            let entry = byCell[cellId]!
            let records = entry.order.compactMap { entry.latest[$0] }
            let distinct = records.count
            if let o = org[cellId], o.updatedAt <= now + organizerFutureSkewSec, now - o.updatedAt < organizerFreshSec {
                cells.append(AggregatedCell(cellId: cellId, status: .ok, level: o.level, reporters: distinct,
                                            reporterBucket: reporterBucketOf(distinct), organizer: true))
                continue
            }
            let agg = aggregateReporterRecords(records)
            let enough = distinct >= minReporters && !agg.sybil && agg.level != nil
            cells.append(AggregatedCell(
                cellId: cellId,
                status: enough ? .ok : .insufficient,
                level: enough ? agg.level : nil,
                reporters: distinct,
                reporterBucket: enough ? reporterBucketOf(distinct) : nil,
                inlierCount: agg.inliers,
                rejectedCount: agg.rejected,
                organizer: false
            ))
        }
        return cells
    }

    /// The three-way UI answer: `no_data`, `insufficient`, or `ok` with a level. A missing cell is never cold.
    public static func lookupCell(_ cells: [AggregatedCell]?, cellId: Int64) -> CellLookup {
        guard let hit = cells?.first(where: { $0.cellId == cellId }) else {
            return CellLookup(status: .noData, level: nil, reporters: 0, reporterBucket: nil)
        }
        return CellLookup(status: hit.status, level: hit.level, reporters: hit.reporters, reporterBucket: hit.reporterBucket)
    }
}

// MARK: - POST /grid signature preimage (HEAT-GRID §4.1)

public enum HeatGridUplinkPreimage {
    /// 17 ASCII bytes of domain separation, disjoint from v1's `linkup-heat-up-v1`.
    public static let domain = "linkup-heat-up-v2"
    public static let length = 63
    public static let unknownPeopleBucket = 255
    /// §9 ruling 2: `cell_id` is a u64 on the wire but anything ≥ 2^40 is refused.
    public static let cellIdLimit: Int64 = 1 << 40

    /// "linkup-heat-up-v2" ‖ cell_id u64 BE ‖ level u8 ‖ people_bucket u8 ‖ window_end u32 BE ‖ install_pubkey (32 B)
    /// = 63 bytes. Refuses values the server would reject instead of signing them.
    public static func signedBytes(cellId: Int64, level: Int, peopleBucket: Int, windowEnd: Int64,
                                   installPublicKey: Data) throws -> Data {
        guard cellId >= 0, cellId < cellIdLimit else {
            throw HeatGrid.GridError(message: "cell_id \(cellId) not a u40 grid cell")
        }
        guard (0...HeatGrid.maxLevel).contains(level) else {
            throw HeatGrid.GridError(message: "level \(level) not in 0..\(HeatGrid.maxLevel)")
        }
        guard (0...4).contains(peopleBucket) || peopleBucket == unknownPeopleBucket else {
            throw HeatGrid.GridError(message: "people_bucket \(peopleBucket) not 0..4 or \(unknownPeopleBucket)")
        }
        guard windowEnd >= 0, windowEnd <= 0xFFFF_FFFF else {
            throw HeatGrid.GridError(message: "window_end \(windowEnd) not a u32")
        }
        guard installPublicKey.count == 32 else { throw HeatGrid.GridError(message: "install_pubkey must be 32 bytes") }
        var out = Data(domain.utf8)
        let id = UInt64(cellId)
        for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8(id >> UInt64(shift) & 0xFF)) }
        out.append(UInt8(level))
        out.append(UInt8(peopleBucket))
        let w = UInt32(windowEnd)
        out.append(contentsOf: [UInt8(w >> 24 & 0xFF), UInt8(w >> 16 & 0xFF), UInt8(w >> 8 & 0xFF), UInt8(w & 0xFF)])
        out.append(installPublicKey)
        return out
    }
}
