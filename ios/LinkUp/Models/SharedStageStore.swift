import Foundation

/// Stage status record matching `SPEC.md §5.4` (BCAST kind `0x02`) and `fixtures/widget-seed.json`.
///
/// Unknown JSON keys are ignored automatically by `Codable`.
/// `updatedAt` and `hllCount` are optional so `fixtures/widget-seed.json` and raw wire payloads
/// decode directly into `StageUpdateRecord`.
public struct StageUpdateRecord: Codable, Identifiable, Equatable, Sendable {
    public let stage: String
    public let act: String
    public let next: String?
    public let queueMin: Int?
    /// Organizer crowd estimate (`0...4`). Never overwritten by on-device HyperLogLog count.
    public let crowd: Int?
    /// Origin `created_at` Unix timestamp (seconds) from the winning `BCAST kind=0x02` frame.
    public let updatedAt: UInt32?
    /// On-device passive BLE device count (CAL-1 2-minute window). Developer detail only: release screens
    /// never show a single people number (CAL-1), they show `peopleRange`.
    public let hllCount: Int?
    /// CAL-1 precomputed people range, e.g. "800–2,000" (nil = not enough data). Written by the app,
    /// read by the widget, so the widget never needs the crowd model. Never taken from wire payloads.
    public let peopleRange: String?

    public var id: String { stage }

    public enum CodingKeys: String, CodingKey {
        case stage
        case act
        case next
        case queueMin = "queue_min"
        case crowd
        case updatedAt = "updated_at"
        case hllCount = "hll_count"
        case peopleRange = "people_range"
    }

    public init(
        stage: String,
        act: String,
        next: String? = nil,
        queueMin: Int? = nil,
        crowd: Int? = nil,
        updatedAt: UInt32? = nil,
        hllCount: Int? = nil,
        peopleRange: String? = nil
    ) {
        self.stage = stage
        self.act = act
        self.next = next
        self.queueMin = queueMin
        self.crowd = crowd
        self.updatedAt = updatedAt
        self.hllCount = hllCount
        self.peopleRange = peopleRange
    }

    /// Validates and decodes a `BCAST kind=0x02` JSON payload per `SPEC.md §5.4`.
    /// Rejects non-empty stage/act violations, negative `queue_min`, or out-of-range `crowd` (`0...4`).
    public static func decodeFromBroadcastPayload(
        _ payloadData: Data,
        createdAt: UInt32
    ) -> StageUpdateRecord? {
        guard !payloadData.isEmpty, payloadData.count <= 392 else { return nil }
        guard let decoded = try? JSONDecoder().decode(StageUpdateRecord.self, from: payloadData) else {
            return nil
        }
        guard !decoded.stage.isEmpty, !decoded.act.isEmpty else { return nil }
        if let queueMin = decoded.queueMin, queueMin < 0 { return nil }
        if let crowd = decoded.crowd, !(0...4).contains(crowd) { return nil }

        // Wire payloads do not carry on-device HLL counts; attach the frame's `created_at`.
        return StageUpdateRecord(
            stage: decoded.stage,
            act: decoded.act,
            next: decoded.next,
            queueMin: decoded.queueMin,
            crowd: decoded.crowd,
            updatedAt: createdAt,
            hllCount: nil
        )
    }

    /// Returns a copy with updated local crowd fields, leaving the organizer's `crowd` untouched.
    public func withHLLCount(_ count: Int?, peopleRange: String? = nil) -> StageUpdateRecord {
        StageUpdateRecord(
            stage: stage,
            act: act,
            next: next,
            queueMin: queueMin,
            crowd: crowd,
            updatedAt: updatedAt,
            hllCount: count,
            peopleRange: peopleRange
        )
    }
}

/// Top-level container matching `fixtures/widget-seed.json`.
public struct WidgetSeedContainer: Codable, Equatable, Sendable {
    public let stages: [StageUpdateRecord]

    public init(stages: [StageUpdateRecord]) {
        self.stages = stages
    }
}

/// App-group-backed store sharing stage updates between the LinkUp app and WidgetKit extension.
public final class SharedStageStore {
    public static let appGroupSuiteName = "group.org.linkup.app"
    public static let storageKey = "linkup.shared.stage_updates.v1"

    /// Hardcoded fallback matching `fixtures/widget-seed.json` if the bundle resource is missing.
    public static let fallbackSeedStages: [StageUpdateRecord] = [
        StageUpdateRecord(
            stage: "Main Stage",
            act: "Signal Coast",
            next: nil,
            queueMin: 12,
            crowd: 3,
            updatedAt: nil,
            hllCount: nil
        ),
        StageUpdateRecord(
            stage: "Garden Stage",
            act: "Night Bloom",
            next: nil,
            queueMin: 3,
            crowd: 1,
            updatedAt: nil,
            hllCount: nil
        )
    ]

    private let userDefaults: UserDefaults
    private let bundle: Bundle
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(
        userDefaults: UserDefaults? = nil,
        bundle: Bundle = .main
    ) {
        self.userDefaults = userDefaults ?? UserDefaults(suiteName: Self.appGroupSuiteName) ?? .standard
        self.bundle = bundle
    }

    /// Loads persisted stage updates, falling back to bundled `widget-seed.json` or hardcoded seed.
    public func loadStages() -> [StageUpdateRecord] {
        if let data = userDefaults.data(forKey: Self.storageKey),
           let decoded = try? decoder.decode([StageUpdateRecord].self, from: data),
           !decoded.isEmpty {
            return decoded
        }
        return loadSeedStages()
    }

    /// Persists stage records to the shared App Group `UserDefaults`.
    public func saveStages(_ stages: [StageUpdateRecord]) {
        guard let data = try? encoder.encode(stages) else { return }
        userDefaults.set(data, forKey: Self.storageKey)
    }

    /// Merges an incoming `BCAST kind=0x02` stage update.
    ///
    /// Rules (`SPEC.md §5.4`):
    /// - Newest `created_at` per `stage` wins (seed records without `updatedAt` are always replaced).
    /// - Existing on-device `hllCount` is preserved; organizer `crowd` is never replaced by `hllCount`.
    @discardableResult
    public func mergeBroadcastUpdate(
        _ incoming: StageUpdateRecord,
        createdAt: UInt32
    ) -> [StageUpdateRecord] {
        var stages = loadStages()

        if let index = stages.firstIndex(where: { $0.stage == incoming.stage }) {
            let existing = stages[index]
            if let existingUpdatedAt = existing.updatedAt, createdAt < existingUpdatedAt {
                return stages
            }
            stages[index] = StageUpdateRecord(
                stage: incoming.stage,
                act: incoming.act,
                next: incoming.next,
                queueMin: incoming.queueMin,
                crowd: incoming.crowd,
                updatedAt: createdAt,
                hllCount: existing.hllCount,
                peopleRange: existing.peopleRange
            )
        } else {
            stages.append(
                StageUpdateRecord(
                    stage: incoming.stage,
                    act: incoming.act,
                    next: incoming.next,
                    queueMin: incoming.queueMin,
                    crowd: incoming.crowd,
                    updatedAt: createdAt,
                    hllCount: nil
                )
            )
        }

        saveStages(stages)
        return stages
    }

    /// Decodes a raw `BCAST kind=0x02` JSON body and merges it into the shared store.
    /// Returns the updated stage list if valid, or `nil` if the JSON fails `SPEC.md §5.4` validation.
    @discardableResult
    public func mergeBroadcastPayload(
        _ payloadJSON: Data,
        createdAt: UInt32
    ) -> [StageUpdateRecord]? {
        guard let record = StageUpdateRecord.decodeFromBroadcastPayload(
            payloadJSON,
            createdAt: createdAt
        ) else {
            return nil
        }
        return mergeBroadcastUpdate(record, createdAt: createdAt)
    }

    /// Updates only the on-device HyperLogLog count for a stage without modifying organizer `crowd`.
    @discardableResult
    public func updateHLLCount(_ count: Int, peopleRange: String? = nil, forStage stage: String) -> [StageUpdateRecord] {
        var stages = loadStages()
        guard let index = stages.firstIndex(where: { $0.stage == stage }) else {
            return stages
        }
        stages[index] = stages[index].withHLLCount(max(0, count), peopleRange: peopleRange)
        saveStages(stages)
        return stages
    }

    /// Writes the local crowd estimate to exactly one stage (`stage`, or none when nil) and clears it
    /// from every other stage, so a stage the user walked away from never keeps a stale range (CAL-1
    /// review, ania). Organizer fields are untouched. Saves only when something changed.
    @discardableResult
    public func setLocalCrowd(_ count: Int, peopleRange: String?, forStage stage: String?) -> [StageUpdateRecord] {
        var stages = loadStages()
        var changed = false
        for index in stages.indices {
            let record = stages[index]
            let isTarget = record.stage == stage
            let newCount: Int? = isTarget ? max(0, count) : nil
            let newRange: String? = isTarget ? peopleRange : nil
            if record.hllCount != newCount || record.peopleRange != newRange {
                stages[index] = record.withHLLCount(newCount, peopleRange: newRange)
                changed = true
            }
        }
        if changed { saveStages(stages) }
        return stages
    }

    /// Resets stored stages to the seed fixture and persists them.
    @discardableResult
    public func resetToSeed() -> [StageUpdateRecord] {
        let seed = loadSeedStages()
        saveStages(seed)
        return seed
    }

    /// Loads `widget-seed.json` from `bundle`, falling back to `fallbackSeedStages`.
    public func loadSeedStages() -> [StageUpdateRecord] {
        if let url = bundle.url(forResource: "widget-seed", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let container = try? decoder.decode(WidgetSeedContainer.self, from: data),
           !container.stages.isEmpty {
            return container.stages
        }
        return Self.fallbackSeedStages
    }
}
