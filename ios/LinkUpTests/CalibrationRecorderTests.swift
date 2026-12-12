import Foundation
import XCTest
@testable import LinkUp

/// CAL-4: per-15 s calibration records. Field names and p75 rule are shared with tools/calibrate.py.
final class CalibrationRecorderTests: XCTestCase {
    private let t0: Double = 1_797_064_800 // multiple of 15

    func testP75NearestRank() {
        XCTAssertNil(CalibrationRecorder.p75([]))
        XCTAssertEqual(CalibrationRecorder.p75([-60]), -60)
        XCTAssertEqual(CalibrationRecorder.p75([-80, -70, -60, -50]), -60)
        XCTAssertEqual(CalibrationRecorder.p75([-90, -80, -70, -60, -50]), -60)
        XCTAssertEqual(CalibrationRecorder.p75([-50, -90, -70]), -50)
    }

    func testFirstCallOpensBucketAndObservationsBeforeAreIgnored() {
        var rec = CalibrationRecorder()
        rec.observeAmbient(address: "x", rssi: -50, at: t0)
        XCTAssertNil(rec.rollIfNeeded(now: t0 + 1))
        XCTAssertNil(rec.rollIfNeeded(now: t0 + 14.9))
        let finished = rec.rollIfNeeded(now: t0 + 15)
        XCTAssertEqual(finished?.bucketDevices, 0)
    }

    func testFinishedBucketCarriesPeersCloseRingAndBounds() throws {
        var rec = CalibrationRecorder()
        _ = rec.rollIfNeeded(now: t0)
        rec.observeAmbient(address: "near", rssi: -65, at: t0 + 1)
        rec.observeAmbient(address: "near", rssi: -72, at: t0 + 2)
        rec.observeAmbient(address: "far", rssi: -85, at: t0 + 3)
        rec.observeAmbient(address: "bad", rssi: 127, at: t0 + 3) // iOS "unavailable"
        rec.observePeer(idHex: "b2b2b2b2b2b2b2b2", rssi: -61, at: t0 + 4)
        rec.observePeer(idHex: "b2b2b2b2b2b2b2b2", rssi: -58, at: t0 + 5)
        rec.observePeer(idHex: "a1a1a1a1a1a1a1a1", rssi: -77, at: t0 + 6)

        let f = try XCTUnwrap(rec.rollIfNeeded(now: t0 + 16))
        XCTAssertEqual(f.startSec, t0)
        XCTAssertEqual(f.endSec, t0 + 15)
        XCTAssertEqual(f.bucketDevices, 2)
        XCTAssertEqual(f.closeRingN, 1) // "near": p75 of [-72, -65] = -65 >= -70
        XCTAssertEqual(f.peers.map(\.id), ["a1a1a1a1a1a1a1a1", "b2b2b2b2b2b2b2b2"])
        XCTAssertEqual(f.peers.map(\.rssiP75), [-77, -58])
        XCTAssertEqual(f.peers.map(\.n), [1, 2])
    }

    func testCloseRingIsUnionOverEightBucketsThenAgesOut() throws {
        var rec = CalibrationRecorder()
        _ = rec.rollIfNeeded(now: t0)
        rec.observeAmbient(address: "a", rssi: -60, at: t0 + 1)
        var last = try XCTUnwrap(rec.rollIfNeeded(now: t0 + 15))
        XCTAssertEqual(last.closeRingN, 1)

        rec.observeAmbient(address: "b", rssi: -60, at: t0 + 16)
        rec.observeAmbient(address: "a", rssi: -60, at: t0 + 17)
        last = try XCTUnwrap(rec.rollIfNeeded(now: t0 + 30))
        XCTAssertEqual(last.closeRingN, 2)

        // Buckets 2..7 empty: "a" (bucket 0) is still inside the 8-bucket window at bucket 7.
        for k in 3...8 {
            last = try XCTUnwrap(rec.rollIfNeeded(now: t0 + Double(k) * 15))
        }
        XCTAssertEqual(last.epoch, rec.epoch(of: t0) + 7)
        XCTAssertEqual(last.closeRingN, 2)

        // At bucket 8, bucket 0 leaves the window, but "a" was also close in bucket 1.
        last = try XCTUnwrap(rec.rollIfNeeded(now: t0 + 9 * 15))
        XCTAssertEqual(last.closeRingN, 2)
        // At bucket 9, bucket 1 leaves too.
        last = try XCTUnwrap(rec.rollIfNeeded(now: t0 + 10 * 15))
        XCTAssertEqual(last.closeRingN, 0)
    }

    func testSkippedBucketsAgeOutCloseRing() throws {
        var rec = CalibrationRecorder()
        _ = rec.rollIfNeeded(now: t0)
        rec.observeAmbient(address: "a", rssi: -60, at: t0 + 1)
        _ = rec.rollIfNeeded(now: t0 + 15 * 20) // app suspended for 5 minutes
        let f = try XCTUnwrap(rec.rollIfNeeded(now: t0 + 15 * 21))
        XCTAssertEqual(f.closeRingN, 0)
    }

    func testSampleAndDeviceCaps() throws {
        var rec = CalibrationRecorder()
        _ = rec.rollIfNeeded(now: t0)
        for i in 0..<(CalibrationRecorder.maxSamplesPerDevice + 4) {
            rec.observePeer(idHex: "p", rssi: i < 4 ? -40 : -90, at: t0 + 1)
        }
        for i in 0..<(CalibrationRecorder.maxDevicesPerBucket + 3) {
            rec.observeAmbient(address: "d\(i)", rssi: -80, at: t0 + 2)
        }
        let f = try XCTUnwrap(rec.rollIfNeeded(now: t0 + 15))
        XCTAssertEqual(f.peers.first?.n, CalibrationRecorder.maxSamplesPerDevice)
        XCTAssertEqual(f.peers.first?.rssiP75, -90) // the 4 oldest (-40) samples were evicted
        XCTAssertEqual(f.bucketDevices, CalibrationRecorder.maxDevicesPerBucket)
        XCTAssertEqual(f.droppedDevices, 3)
    }

    func testRecordEncodesCalibrateToolFieldNames() throws {
        let record = CalibrationWindowRecord(
            v: 1, kind: "cal_window", os: "ios", model: "iPhone15,2", dev: "a1a1a1a1a1a1a1a1",
            bucketStartMs: 1_797_064_800_000, tsMs: 1_797_064_815_000, nWindow: 123.45,
            closeRingN: 7, closeRingDbm: -70, fgSec: 15, bucketDevices: 40, droppedDevices: 0,
            peers: [.init(id: "b2b2b2b2b2b2b2b2", rssiP75: -61, n: 9)]
        )
        let obj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any]
        )
        XCTAssertEqual(
            Set(obj.keys),
            ["v", "kind", "os", "model", "dev", "bucket_start_ms", "ts_ms", "n_window", "close_ring_n",
             "close_ring_dbm", "fg_sec", "bucket_devices", "dropped_devices", "peers"]
        )
        let peer = try XCTUnwrap((obj["peers"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(peer.keys), ["id", "rssi_p75", "n"])
    }

    func testLogFileAppendsLinesAndClears() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cal-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = CalibrationLogFile(fileURL: url)
        let record = CalibrationWindowRecord(
            v: 1, kind: "cal_window", os: "ios", model: "x", dev: "d", bucketStartMs: 0, tsMs: 15_000,
            nWindow: 1, closeRingN: 0, closeRingDbm: -70, fgSec: 15, bucketDevices: 1, droppedDevices: 0, peers: []
        )
        file.append(record)
        file.append(record)
        XCTAssertEqual(file.lineCount(), 2)
        file.clear()
        XCTAssertEqual(file.lineCount(), 0)
    }
}
