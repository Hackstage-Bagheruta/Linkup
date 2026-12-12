import Foundation

// MARK: - CAL-4 calibration logging (DEBUG builds only; see docs/CALIBRATION_PLAN.md)

/// One finished 15 s bucket, as written to `cal-v1.jsonl` (one JSON object per line).
/// Field names are the contract with `tools/calibrate.py`.
public struct CalibrationWindowRecord: Encodable, Equatable, Sendable {
    public struct Peer: Encodable, Equatable, Sendable {
        /// LinkUp `user_id`, 16 hex chars (same form as LOG-v1 `peer`).
        public let id: String
        /// 75th percentile (nearest rank) of the raw RSSI samples in the bucket, dBm.
        public let rssiP75: Int
        public let n: Int

        enum CodingKeys: String, CodingKey {
            case id
            case rssiP75 = "rssi_p75"
            case n
        }
    }

    public let v: Int
    public let kind: String
    public let os: String
    public let model: String
    public let dev: String
    public let bucketStartMs: Int64
    public let tsMs: Int64
    /// Union HLL estimate over the 2-minute window ending at the end of this bucket.
    public let nWindow: Double
    /// Distinct advertisers in the window whose per-bucket RSSI p75 was >= `closeRingDbm`.
    public let closeRingN: Int
    public let closeRingDbm: Int
    /// Seconds of foreground, unfiltered scanning credited inside the window.
    public let fgSec: Double
    /// Distinct advertisers seen in this bucket alone (exact, capped at `maxDevicesPerBucket`).
    public let bucketDevices: Int
    public let droppedDevices: Int
    public let peers: [Peer]

    enum CodingKeys: String, CodingKey {
        case v, kind, os, model, dev
        case bucketStartMs = "bucket_start_ms"
        case tsMs = "ts_ms"
        case nWindow = "n_window"
        case closeRingN = "close_ring_n"
        case closeRingDbm = "close_ring_dbm"
        case fgSec = "fg_sec"
        case bucketDevices = "bucket_devices"
        case droppedDevices = "dropped_devices"
        case peers
    }
}

/// Collects per-bucket RSSI samples for the CAL-4 logs. Pure value type, driven by the caller's clock,
/// so it can be unit tested. The caller must call `rollIfNeeded(now:)` *before* feeding the same instant
/// to `WindowedCrowdEstimator`, so `n_window` is read before the new bucket recycles the oldest slot.
public struct CalibrationRecorder: Equatable, Sendable {
    public static let closeRingThresholdDbm = -70
    public static let maxSamplesPerDevice = 16
    public static let maxDevicesPerBucket = 4096

    /// A bucket that just ended; the caller adds `n_window` / `fg_sec` from its estimator.
    public struct FinishedBucket: Equatable, Sendable {
        public let epoch: Int64
        public let startSec: Double
        public let endSec: Double
        public let closeRingN: Int
        public let bucketDevices: Int
        public let droppedDevices: Int
        public let peers: [CalibrationWindowRecord.Peer]
    }

    public let bucketSec: Double
    public let bucketCount: Int
    public let closeRingDbm: Int

    private var currentEpoch: Int64?
    private var ambient: [String: [Int]] = [:]
    private var peers: [String: [Int]] = [:]
    private var droppedDevices = 0
    /// Close-ring address sets of recent buckets, oldest first (at most `bucketCount`).
    private var closeSets: [(epoch: Int64, ids: Set<String>)] = []

    public init(
        bucketSec: Double = CrowdModelConstants.cal1.bucketSec,
        bucketCount: Int = CrowdModelConstants.cal1.bucketCount,
        closeRingDbm: Int = CalibrationRecorder.closeRingThresholdDbm
    ) {
        self.bucketSec = bucketSec
        self.bucketCount = max(1, bucketCount)
        self.closeRingDbm = closeRingDbm
    }

    public static func == (lhs: CalibrationRecorder, rhs: CalibrationRecorder) -> Bool {
        lhs.currentEpoch == rhs.currentEpoch && lhs.ambient == rhs.ambient && lhs.peers == rhs.peers
            && lhs.droppedDevices == rhs.droppedDevices
            && lhs.closeSets.map(\.epoch) == rhs.closeSets.map(\.epoch)
            && lhs.closeSets.map(\.ids) == rhs.closeSets.map(\.ids)
    }

    public func epoch(of t: Double) -> Int64 {
        Int64((t / bucketSec).rounded(.down))
    }

    /// Nearest-rank 75th percentile: sorted[ceil(0.75·n) − 1]. Matches `tools/calibrate.py`.
    public static func p75(_ samples: [Int]) -> Int? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        let rank = Int((0.75 * Double(sorted.count)).rounded(.up))
        return sorted[max(0, rank - 1)]
    }

    /// Finishes the open bucket if `now` lies in a later bucket. Returns nil otherwise.
    public mutating func rollIfNeeded(now: Double) -> FinishedBucket? {
        let e = epoch(of: now)
        guard let open = currentEpoch else {
            currentEpoch = e
            return nil
        }
        guard e > open else { return nil }

        var closeIds = Set<String>()
        for (id, samples) in ambient {
            if let p = Self.p75(samples), p >= closeRingDbm {
                closeIds.insert(id)
            }
        }
        closeSets.append((epoch: open, ids: closeIds))
        closeSets.removeAll { $0.epoch <= open - Int64(bucketCount) }
        var union = Set<String>()
        for set in closeSets { union.formUnion(set.ids) }

        let peerRecords = peers.keys.sorted().compactMap { id -> CalibrationWindowRecord.Peer? in
            guard let samples = peers[id], let p = Self.p75(samples) else { return nil }
            return CalibrationWindowRecord.Peer(id: id, rssiP75: p, n: samples.count)
        }

        let finished = FinishedBucket(
            epoch: open,
            startSec: Double(open) * bucketSec,
            endSec: Double(open + 1) * bucketSec,
            closeRingN: union.count,
            bucketDevices: ambient.count,
            droppedDevices: droppedDevices,
            peers: peerRecords
        )
        currentEpoch = e
        ambient.removeAll(keepingCapacity: true)
        peers.removeAll(keepingCapacity: true)
        droppedDevices = 0
        return finished
    }

    /// Any advertiser (rotating address / identifier), as fed to the crowd estimator.
    public mutating func observeAmbient(address: String, rssi: Int, at t: Double) {
        guard isCurrent(t), Self.isValid(rssi) else { return }
        if ambient[address] == nil, ambient.count >= Self.maxDevicesPerBucket {
            droppedDevices += 1
            return
        }
        Self.append(rssi, to: &ambient[address, default: []])
    }

    /// A LinkUp peer identified by its `user_id` (16 hex chars), for the bench RSSI fits.
    public mutating func observePeer(idHex: String, rssi: Int, at t: Double) {
        guard isCurrent(t), Self.isValid(rssi) else { return }
        Self.append(rssi, to: &peers[idHex, default: []])
    }

    private func isCurrent(_ t: Double) -> Bool {
        guard let open = currentEpoch else { return false }
        return epoch(of: t) == open
    }

    private static func isValid(_ rssi: Int) -> Bool {
        rssi >= -127 && rssi < 0
    }

    private static func append(_ rssi: Int, to samples: inout [Int]) {
        if samples.count >= maxSamplesPerDevice {
            samples.removeFirst()
        }
        samples.append(rssi)
    }
}

/// Append-only `cal-v1.jsonl` in Documents. Stops writing at `maxBytes`; export / clear from Settings → Developer.
public final class CalibrationLogFile: @unchecked Sendable {
    public static let defaultFileName = "cal-v1.jsonl"
    public static let maxBytes = 5 * 1024 * 1024

    public let fileURL: URL
    private let queue = DispatchQueue(label: "org.linkup.calibration-log")
    private let encoder: JSONEncoder

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = docs.appendingPathComponent(Self.defaultFileName, isDirectory: false)
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = enc
    }

    public func append(_ record: CalibrationWindowRecord) {
        guard var line = try? encoder.encode(record) else { return }
        line.append(0x0A)
        queue.async { [fileURL] in
            let fm = FileManager.default
            if !fm.fileExists(atPath: fileURL.path) {
                fm.createFile(atPath: fileURL.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            guard size + UInt64(line.count) <= UInt64(Self.maxBytes) else { return }
            try? handle.write(contentsOf: line)
        }
    }

    /// Ensures the file exists and returns its URL for the share sheet.
    public func exportURL() -> URL {
        queue.sync {
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            }
        }
        return fileURL
    }

    public func lineCount() -> Int {
        queue.sync {
            guard let data = try? Data(contentsOf: fileURL) else { return 0 }
            return data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        }
    }

    public func clear() {
        queue.sync {
            try? Data().write(to: fileURL, options: .atomic)
        }
    }

    /// e.g. "iPhone15,2" on a device; the simulator reports its host architecture.
    public static let hardwareModel: String = {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }()
}
