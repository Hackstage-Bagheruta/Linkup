import CoreBluetooth
import CoreLocation
import XCTest
@testable import LinkUp

/// CAL-3 (20b681fb): close-ring levels, hysteresis, organizer fusion, stage geofence, beacon filter, batching.
final class CrowdLevelTests: XCTestCase {

    // MARK: Levels (§6.2 priors 24 / 60 / 90 / 120)

    func testLevelThresholds() {
        let cases: [(Int, Int)] = [(0, 0), (23, 0), (24, 1), (59, 1), (60, 2), (89, 2), (90, 3), (119, 3), (120, 4), (500, 4)]
        for (count, level) in cases {
            XCTAssertEqual(CrowdLevelModel.level(closeRingCount: count), level, "count \(count)")
        }
        XCTAssertEqual(CrowdScale.label(forLevel: CrowdLevelModel.level(closeRingCount: 120)), "Packed")
    }

    func testCloseRingUsesMinus70AfterOffset() {
        XCTAssertTrue(CrowdLevelModel.isInCloseRing(rssi: -70))
        XCTAssertTrue(CrowdLevelModel.isInCloseRing(rssi: -45))
        XCTAssertFalse(CrowdLevelModel.isInCloseRing(rssi: -71))
        XCTAssertFalse(CrowdLevelModel.isInCloseRing(rssi: 127), "127 = RSSI unavailable")
        var shifted = CrowdLevelConstants.cal3
        shifted.iosRssiOffsetDb = 3
        XCTAssertTrue(CrowdLevelModel.isInCloseRing(rssi: -73, constants: shifted))
    }

    func testHysteresisNeedsTwoWindows() {
        var h = CrowdLevelHysteresis()
        XCTAssertEqual(h.update(rawLevel: 1, epoch: 10), 1, "first level is shown directly")
        XCTAssertEqual(h.update(rawLevel: 3, epoch: 11), 1, "one window is not enough")
        XCTAssertEqual(h.update(rawLevel: 3, epoch: 11), 1, "same window counts once")
        XCTAssertEqual(h.update(rawLevel: 3, epoch: 12), 3, "second consecutive window")
        XCTAssertEqual(h.update(rawLevel: 2, epoch: 13), 3)
        XCTAssertEqual(h.update(rawLevel: 4, epoch: 14), 3, "candidate changed: start over")
        XCTAssertEqual(h.update(rawLevel: 4, epoch: 15), 4)
        XCTAssertNil(h.update(rawLevel: nil, epoch: 16), "not enough data hides the level")
    }

    func testHysteresisRequiresConsecutiveWindows() {
        var h = CrowdLevelHysteresis()
        h.update(rawLevel: 1, epoch: 20)
        XCTAssertEqual(h.update(rawLevel: 3, epoch: 21), 1)
        XCTAssertEqual(h.update(rawLevel: 3, epoch: 23), 1, "epoch 22 was skipped: 21 and 23 are not consecutive")
        XCTAssertEqual(h.update(rawLevel: 3, epoch: 24), 3, "23 → 24 is consecutive")

        var g = CrowdLevelHysteresis()
        g.update(rawLevel: 0, epoch: 30)
        g.update(rawLevel: 2, epoch: 31)
        XCTAssertEqual(g.update(rawLevel: 0, epoch: 32), 0, "back to the shown level clears the candidate")
        XCTAssertEqual(g.update(rawLevel: 2, epoch: 33), 0, "a fresh streak starts at 1")
        XCTAssertEqual(g.update(rawLevel: 2, epoch: 34), 2)
    }

    // MARK: Fusion (§6.3)

    func testOrganizerWinsWhileFreshThenLocal() {
        let now = Date(timeIntervalSince1970: 1_797_064_800)
        let fresh = FusedCrowdLevel.fuse(organizerLevel: 1, organizerUpdatedAt: now.addingTimeInterval(-14 * 60),
                                         localLevel: 4, now: now)
        XCTAssertEqual(fresh, FusedCrowdLevel(level: 1, source: .organizer))

        let stale = FusedCrowdLevel.fuse(organizerLevel: 1, organizerUpdatedAt: now.addingTimeInterval(-15 * 60),
                                         localLevel: 4, now: now)
        XCTAssertEqual(stale, FusedCrowdLevel(level: 4, source: .local), "stale after 15 min")

        XCTAssertEqual(FusedCrowdLevel.fuse(organizerLevel: nil, organizerUpdatedAt: nil, localLevel: 2, now: now),
                       FusedCrowdLevel(level: 2, source: .local))
        XCTAssertNil(FusedCrowdLevel.fuse(organizerLevel: 3, organizerUpdatedAt: now.addingTimeInterval(-3600),
                                          localLevel: nil, now: now))
        XCTAssertEqual(FusedCrowdLevel.fuse(organizerLevel: 9, organizerUpdatedAt: now, localLevel: nil, now: now)?.level, 4,
                       "clamped to the 0…4 scale")
    }

    // MARK: Geofence

    private func nibiruDocument() throws -> FestivalMapDocument {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/map/nibiru.geojson")
        return try FestivalMapDocument.decode(from: Data(contentsOf: url))
    }

    func testGeofenceFindsStageFromNibiruPolygons() throws {
        let fence = StageGeofence(document: try nibiruDocument())
        XCTAssertEqual(fence.stageName(at: CLLocationCoordinate2D(latitude: 43.96585, longitude: 28.64305)), "Main Stage")
        XCTAssertEqual(fence.stageName(at: CLLocationCoordinate2D(latitude: 43.96300, longitude: 28.64520)), "Garden Stage")
        XCTAssertNil(fence.stageName(at: CLLocationCoordinate2D(latitude: 43.9640, longitude: 28.6440)), "between stages → Near you")
        XCTAssertNil(fence.stageName(at: CLLocationCoordinate2D(latitude: 44.4268, longitude: 26.1025)), "far away")
    }

    func testPolygonHoleIsOutside() {
        let outer: [[Double]] = [[0, 0], [10, 0], [10, 10], [0, 10], [0, 0]]
        let hole: [[Double]] = [[4, 4], [6, 4], [6, 6], [4, 6], [4, 4]]
        XCTAssertTrue(StageGeofence.contains(rings: [outer, hole], lon: 2, lat: 2))
        XCTAssertFalse(StageGeofence.contains(rings: [outer, hole], lon: 5, lat: 5))
        XCTAssertFalse(StageGeofence.contains(rings: [outer], lon: 11, lat: 5))
    }

    // MARK: Beacon filter

    func testDropsIBeaconAndEddystone() {
        let iBeacon = Data([0x4C, 0x00, 0x02, 0x15] + [UInt8](repeating: 0xAB, count: 21))
        XCTAssertTrue(AdvertClassifier.isInfrastructureBeacon(advertisementData: [CBAdvertisementDataManufacturerDataKey: iBeacon]))
        XCTAssertTrue(AdvertClassifier.isInfrastructureBeacon(advertisementData: [CBAdvertisementDataServiceUUIDsKey: [CBUUID(string: "FEAA")]]))
        XCTAssertTrue(AdvertClassifier.isInfrastructureBeacon(advertisementData: [CBAdvertisementDataServiceDataKey: [CBUUID(string: "FEAA"): Data([0x10])]]))

        let appleContinuity = Data([0x4C, 0x00, 0x10, 0x05, 0x01])
        XCTAssertFalse(AdvertClassifier.isInfrastructureBeacon(advertisementData: [CBAdvertisementDataManufacturerDataKey: appleContinuity]),
                       "ordinary iPhone adverts still count")
        XCTAssertFalse(AdvertClassifier.isInfrastructureBeacon(advertisementData: [CBAdvertisementDataServiceUUIDsKey: [BLEConstants.serviceUUID]]))
        XCTAssertFalse(AdvertClassifier.isInfrastructureBeacon(advertisementData: [:]))
    }

    // MARK: Batching

    func testBatcherKeepsStrongestRssiPerDeviceAndClears() {
        let batcher = PassiveAdvertBatcher()
        batcher.record(deviceId: "A", rssi: -80, at: 1)
        batcher.record(deviceId: "A", rssi: -60, at: 2)
        batcher.record(deviceId: "A", rssi: 127, at: 3)
        batcher.record(deviceId: "B", rssi: -90, at: 2)
        let batch = batcher.drain().sorted { $0.deviceId < $1.deviceId }
        XCTAssertEqual(batch, [
            .init(deviceId: "A", rssi: -60, seenAt: 3, epoch: 0, samples: []),
            .init(deviceId: "B", rssi: -90, seenAt: 2, epoch: 0, samples: []),
        ])
        XCTAssertTrue(batcher.drain().isEmpty)
    }

    /// A batch spanning a 15 s boundary keeps the device once per bucket, so both buckets count it.
    func testBatcherSplitsDevicePerBucket() {
        let batcher = PassiveAdvertBatcher()
        batcher.record(deviceId: "A", rssi: -70, at: 14)
        batcher.record(deviceId: "A", rssi: -75, at: 16)
        let batch = batcher.drain().sorted { $0.epoch < $1.epoch }
        XCTAssertEqual(batch.map(\.epoch), [0, 1])
        XCTAssertEqual(batch.map(\.rssi), [-70, -75])
    }

    /// CAL-4 (DEBUG): raw samples kept for the calibration log, last 16 per device per bucket, like
    /// CalibrationRecorder's own cap.
    func testBatcherKeepsRawSamplesForCalibration() {
        let batcher = PassiveAdvertBatcher(keepsSamples: true)
        for i in 0..<20 {
            batcher.record(deviceId: "A", rssi: -50 - i, at: 1 + Double(i) * 0.1)
        }
        batcher.record(deviceId: "A", rssi: -40, at: 15.5)
        let batch = batcher.drain().sorted { $0.epoch < $1.epoch }
        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(batch[0].samples, Array((4..<20).map { -50 - $0 }))
        XCTAssertEqual(batch[0].samples.count, CalibrationRecorder.maxSamplesPerDevice)
        XCTAssertEqual(batch[0].rssi, -50)
        XCTAssertEqual(batch[1].samples, [-40])

        var recorder = CalibrationRecorder()
        _ = recorder.rollIfNeeded(now: 1)
        for rssi in batch[0].samples {
            recorder.observeAmbient(address: "A", rssi: rssi, at: batch[0].seenAt)
        }
        let finished = recorder.rollIfNeeded(now: 15.5)
        XCTAssertEqual(finished?.bucketDevices, 1)
    }

    /// 2000 adverts/s from a BLE-like background queue for 2 s, drained like the 2 s refresh: recording must be
    /// cheap enough that the BLE queue never backs up and the main-actor drain stays far below a frame budget.
    func testTwoThousandAdvertsPerSecondStayCheap() {
        let batcher = PassiveAdvertBatcher()
        let queue = DispatchQueue(label: "test.ble")
        let ids = (0..<1500).map { "device-\($0)" }
        let start = Date()
        queue.sync {
            for i in 0..<4000 {
                batcher.record(deviceId: ids[i % ids.count], rssi: -50 - (i % 40), at: 1_797_064_800 + Double(i) / 2000)
            }
        }
        let recordSec = Date().timeIntervalSince(start)

        let drainStart = Date()
        let batch = batcher.drain()
        var estimator = WindowedCrowdEstimator()
        var closeRing = WindowedCrowdEstimator()
        for advert in batch {
            estimator.observe(address: advert.deviceId, at: advert.seenAt)
            if CrowdLevelModel.isInCloseRing(rssi: advert.rssi) {
                closeRing.observe(address: advert.deviceId, at: advert.seenAt)
            }
        }
        let drainSec = Date().timeIntervalSince(drainStart)

        XCTAssertEqual(batch.count, 1500, "one entry per device per batch")
        XCTAssertLessThan(recordSec, 0.5, "4000 records took \(recordSec) s")
        XCTAssertLessThan(drainSec, 0.1, "main-actor drain took \(drainSec) s")
    }
}
