import CoreBluetooth
import CoreLocation
import Foundation

// CAL-3 (20b681fb), per docs/research/crowd-calibration.md §4.3, §6, §9 items 5–8:
// crowd levels from the close ring, fusion with the organizer level, geofenced stage attribution,
// advert batching off the main actor, and dropping iBeacon / Eddystone frames.

// MARK: - Constants

/// All CAL-3 numbers in one place. The thresholds and the RSSI offset are priors from the research report.
public struct CrowdLevelConstants: Equatable, Sendable {
    /// "Close ring": devices at or above this RSSI after the platform offset (~4–5 m in a crowd).
    public var closeRingRssiDbm: Int = -70
    /// UNCALIBRATED: iOS receive offset added to raw RSSI before the close-ring test; 0 until measured.
    public var iosRssiOffsetDb: Int = 0
    /// UNCALIBRATED: close-ring device counts (2-minute window) where Easy / Busy / Crowded / Packed start
    /// (§6.2, mid a = 0.6). Below the first value is Quiet.
    public var levelThresholds: [Int] = [24, 60, 90, 120]
    /// A new local level must be seen in this many consecutive 15 s windows before it is shown (§6.2).
    public var hysteresisWindows: Int = 2
    /// The organizer level wins while it is younger than this (§6.3).
    public var organizerFreshSec: TimeInterval = 15 * 60

    public static let cal3 = CrowdLevelConstants()
}

// MARK: - Levels

public enum CrowdLevelModel {
    /// Close-ring device count → level 0 Quiet … 4 Packed (CrowdScale levels and colours).
    public static func level(closeRingCount: Int, constants: CrowdLevelConstants = .cal3) -> Int {
        constants.levelThresholds.filter { closeRingCount >= $0 }.count
    }

    /// True when the advert counts toward the close ring.
    public static func isInCloseRing(rssi: Int, constants: CrowdLevelConstants = .cal3) -> Bool {
        // CoreBluetooth reports 127 when RSSI is unavailable.
        guard rssi != 127 else { return false }
        return rssi + constants.iosRssiOffsetDb >= constants.closeRingRssiDbm
    }
}

/// Shows a new level only after it held for `hysteresisWindows` consecutive 15 s windows (§6.2).
/// Windows must be adjacent (epoch, epoch + 1, …); a gap or a different candidate starts the count again.
public struct CrowdLevelHysteresis: Equatable, Sendable {
    public private(set) var shown: Int?
    private var candidate: Int?
    private var candidateLastEpoch: Int64?
    private var candidateStreak = 0
    private let required: Int

    public init(constants: CrowdLevelConstants = .cal3) {
        required = max(1, constants.hysteresisWindows)
    }

    /// Feeds the raw level computed in window `epoch` (several calls per window count once).
    /// `nil` (not enough data) clears the shown level at once.
    @discardableResult
    public mutating func update(rawLevel: Int?, epoch: Int64) -> Int? {
        guard let rawLevel else {
            shown = nil
            clearCandidate()
            return nil
        }
        if shown == nil || rawLevel == shown {
            // First level after missing data, or back to the shown level: show it directly.
            shown = rawLevel
            clearCandidate()
            return shown
        }
        if candidate != rawLevel {
            candidate = rawLevel
            candidateLastEpoch = epoch
            candidateStreak = 1
        } else if let last = candidateLastEpoch, epoch != last {
            // Consecutive only: the next window extends the streak, any gap restarts it.
            candidateStreak = epoch == last + 1 ? candidateStreak + 1 : 1
            candidateLastEpoch = epoch
        }
        if candidateStreak >= required {
            shown = rawLevel
            clearCandidate()
        }
        return shown
    }

    private mutating func clearCandidate() {
        candidate = nil
        candidateLastEpoch = nil
        candidateStreak = 0
    }
}

/// The level shown for a place: the organizer's while fresh, otherwise the local estimate (§6.3).
public struct FusedCrowdLevel: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case organizer
        case local
    }

    public let level: Int
    public let source: Source

    public static func fuse(
        organizerLevel: Int?,
        organizerUpdatedAt: Date?,
        localLevel: Int?,
        now: Date,
        constants: CrowdLevelConstants = .cal3
    ) -> FusedCrowdLevel? {
        if let organizerLevel, let organizerUpdatedAt,
           now.timeIntervalSince(organizerUpdatedAt) < constants.organizerFreshSec {
            return FusedCrowdLevel(level: CrowdScale.clampedLevel(organizerLevel), source: .organizer)
        }
        guard let localLevel else { return nil }
        return FusedCrowdLevel(level: CrowdScale.clampedLevel(localLevel), source: .local)
    }
}

// MARK: - Advert classification

public enum AdvertClassifier {
    /// Eddystone service UUID (0xFEAA).
    static let eddystoneUUID = CBUUID(string: "FEAA")

    /// iBeacon: Apple company id 0x004C (little-endian) followed by type 0x02, length 0x15.
    public static func isIBeacon(manufacturerData: Data?) -> Bool {
        guard let data = manufacturerData, data.count >= 4 else { return false }
        let b = Array(data.prefix(4))
        return b[0] == 0x4C && b[1] == 0x00 && b[2] == 0x02 && b[3] == 0x15
    }

    public static func isEddystone(serviceUUIDs: [CBUUID], serviceDataUUIDs: [CBUUID]) -> Bool {
        serviceUUIDs.contains(eddystoneUUID) || serviceDataUUIDs.contains(eddystoneUUID)
    }

    /// Fixed infrastructure beacons are not people: drop them before counting (§9 item 7).
    public static func isInfrastructureBeacon(advertisementData: [String: Any]) -> Bool {
        let manufacturer = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let serviceData = (advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data])
            .map { Array($0.keys) } ?? []
        return isIBeacon(manufacturerData: manufacturer)
            || isEddystone(serviceUUIDs: services, serviceDataUUIDs: serviceData)
    }
}

// MARK: - Stage geofence

/// Offline stage attribution: a phone counts toward a stage only when its location fix is inside that
/// stage's polygon in the bundled map (§6.3). Without a fix → `nil`, shown as "Near you".
public struct StageGeofence: Sendable {
    struct Fence: Sendable {
        let stageName: String
        /// Outer ring then holes, as [lon, lat] pairs.
        let rings: [[[Double]]]
    }

    let fences: [Fence]

    public init(document: FestivalMapDocument) {
        fences = document.features.compactMap { feature in
            guard feature.properties.kind == .stage,
                  let name = feature.matchedStageName,
                  case .polygon(let rings) = feature.geometry,
                  !rings.isEmpty else { return nil }
            return Fence(stageName: name, rings: rings)
        }
    }

    public static let bundled: StageGeofence? = (try? FestivalMapDocument.loadBundled()).map(StageGeofence.init)

    /// Stage name whose polygon contains the coordinate, or `nil`.
    public func stageName(at coordinate: CLLocationCoordinate2D) -> String? {
        let lon = coordinate.longitude
        let lat = coordinate.latitude
        for fence in fences where Self.contains(rings: fence.rings, lon: lon, lat: lat) {
            return fence.stageName
        }
        return nil
    }

    static func contains(rings: [[[Double]]], lon: Double, lat: Double) -> Bool {
        guard let outer = rings.first, ringContains(outer, lon: lon, lat: lat) else { return false }
        return !rings.dropFirst().contains { ringContains($0, lon: lon, lat: lat) }
    }

    /// Even-odd ray casting on [lon, lat] vertices.
    static func ringContains(_ ring: [[Double]], lon: Double, lat: Double) -> Bool {
        let pts = ring.filter { $0.count >= 2 }
        guard pts.count >= 3 else { return false }
        var inside = false
        var j = pts.count - 1
        for i in 0..<pts.count {
            let xi = pts[i][0], yi = pts[i][1]
            let xj = pts[j][0], yj = pts[j][1]
            if (yi > lat) != (yj > lat), lon < (xj - xi) * (lat - yi) / (yj - yi) + xi {
                inside.toggle()
            }
            j = i
        }
        return inside
    }
}

// MARK: - Advert batching (iOS throttling)

/// Collects passive adverts on the BLE queue without touching the main actor. The 2 s crowd refresh drains
/// it once (§9, last row of §8). Within a batch each device is kept once per 15 s bucket, with its strongest
/// RSSI, so a batch that spans a bucket boundary still credits the device to both buckets.
/// With `keepsSamples` (DEBUG, CAL-4) each entry also carries the raw RSSI samples, at most
/// `CalibrationRecorder.maxSamplesPerDevice` (the most recent ones), so the calibration log sees every advert.
public final class PassiveAdvertBatcher: @unchecked Sendable {
    public struct Advert: Equatable, Sendable {
        public let deviceId: String
        public let rssi: Int
        public let seenAt: Double
        /// floor(seenAt / bucketSec).
        public let epoch: Int64
        /// Raw RSSI samples in arrival order (empty unless `keepsSamples`).
        public let samples: [Int]
    }

    private struct Key: Hashable {
        let epoch: Int64
        let deviceId: String
    }

    /// Hard cap per batch, so a burst can't grow memory without bound (later devices wait one batch).
    public static let maxDevicesPerBatch = 20_000

    public let bucketSec: Double
    public let keepsSamples: Bool
    public let maxSamplesPerDevice: Int

    private let lock = NSLock()
    private var pending: [Key: Advert] = [:]

    public init(
        bucketSec: Double = CrowdModelConstants.cal1.bucketSec,
        keepsSamples: Bool = false,
        maxSamplesPerDevice: Int = CalibrationRecorder.maxSamplesPerDevice
    ) {
        self.bucketSec = bucketSec
        self.keepsSamples = keepsSamples
        self.maxSamplesPerDevice = maxSamplesPerDevice
    }

    public func epoch(of t: Double) -> Int64 {
        Int64((t / bucketSec).rounded(.down))
    }

    /// Called from the BLE queue for every advert. O(1), no allocation beyond the dictionary entry.
    public func record(deviceId: String, rssi: Int, at t: Double) {
        let key = Key(epoch: epoch(of: t), deviceId: deviceId)
        lock.lock()
        defer { lock.unlock() }
        if let existing = pending[key] {
            var samples = existing.samples
            if keepsSamples {
                if samples.count >= maxSamplesPerDevice { samples.removeFirst() }
                samples.append(rssi)
            }
            let strongest = rssi != 127 && (existing.rssi == 127 || rssi > existing.rssi)
            pending[key] = Advert(
                deviceId: deviceId,
                rssi: strongest ? rssi : existing.rssi,
                seenAt: max(t, existing.seenAt),
                epoch: key.epoch,
                samples: samples
            )
        } else if pending.count < Self.maxDevicesPerBatch {
            pending[key] = Advert(
                deviceId: deviceId,
                rssi: rssi,
                seenAt: t,
                epoch: key.epoch,
                samples: keepsSamples ? [rssi] : []
            )
        }
    }

    /// Returns and clears everything collected since the last drain.
    public func drain() -> [Advert] {
        lock.lock()
        let batch = Array(pending.values)
        pending.removeAll(keepingCapacity: true)
        lock.unlock()
        return batch
    }
}
