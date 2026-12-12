import Foundation
import XCTest
@testable import LinkUp

/// CAL-1: replays `core/signal/traces/windowed_hll_vectors.json` (JS reference) and checks the
/// window, rotation, foreground accounting, min-sample rule and people range.
final class WindowedCrowdTests: XCTestCase {
    private var vectorsURL: URL {
        // #filePath = <repo>/ios/LinkUpTests/WindowedCrowdTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("core/signal/traces/windowed_hll_vectors.json")
    }

    private func loadVectors() throws -> [String: Any] {
        let data = try Data(contentsOf: vectorsURL)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func deviceId(_ i: Int) -> String {
        String(format: "02:00:01:%02x:%02x:%02x", (i >> 16) & 0xff, (i >> 8) & 0xff, i & 0xff)
    }

    private func double(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    private func assertDisplay(_ got: CrowdDisplay, _ expected: [String: Any], _ context: String) {
        let devices = (expected["devices"] as? NSNumber)?.intValue
        XCTAssertEqual(got.devices, devices, "\(context) devices")
        switch expected["state"] as? String {
        case "insufficient":
            XCTAssertEqual(got, .insufficient(devices: devices ?? -1), context)
        case "range":
            XCTAssertEqual(
                got,
                .range(
                    devices: devices ?? -1,
                    low: (expected["low"] as? NSNumber)?.intValue ?? -1,
                    high: (expected["high"] as? NSNumber)?.intValue ?? -1,
                    text: expected["text"] as? String ?? ""
                ),
                context
            )
        default:
            XCTFail("\(context): unknown state")
        }
    }

    func testConstantsMatchReference() throws {
        let constants = try XCTUnwrap(try loadVectors()["constants"] as? [String: Any])
        let c = CrowdModelConstants.cal1
        XCTAssertEqual(double(constants["bucketSec"]), c.bucketSec)
        XCTAssertEqual((constants["bucketCount"] as? NSNumber)?.intValue, c.bucketCount)
        XCTAssertEqual((constants["precision"] as? NSNumber)?.intValue, c.precision)
        XCTAssertEqual(double(constants["minForegroundSec"]), c.minForegroundSec)
        XCTAssertEqual((constants["minDevices"] as? NSNumber)?.intValue, c.minDevices)
        XCTAssertEqual(double(constants["aPrior"]), c.aPrior)
        XCTAssertEqual(double(constants["aMin"]), c.aMin)
        XCTAssertEqual(double(constants["aMax"]), c.aMax)
        XCTAssertEqual(double(constants["pDet"]), c.pDet)
        XCTAssertEqual((constants["nStatic"] as? NSNumber)?.intValue, c.nStatic)
    }

    func testRoundPeopleVectors() throws {
        let vectors = try XCTUnwrap(try loadVectors()["round_people_vectors"] as? [[String: Any]])
        XCTAssertFalse(vectors.isEmpty)
        for v in vectors {
            let value = try XCTUnwrap(double(v["value"]))
            XCTAssertEqual(CrowdDisplay.roundPeople(value), (v["expected"] as? NSNumber)?.intValue, "roundPeople(\(value))")
        }
    }

    func testDisplayVectors() throws {
        let vectors = try XCTUnwrap(try loadVectors()["display_vectors"] as? [[String: Any]])
        for v in vectors {
            let estimate = try XCTUnwrap(double(v["estimate"]))
            let fg = try XCTUnwrap(double(v["foreground_sec"]))
            let expected = try XCTUnwrap(v["expected"] as? [String: Any])
            assertDisplay(CrowdDisplay.make(estimate: estimate, foregroundSec: fg), expected, "display(\(estimate), \(fg))")
        }
    }

    /// CAL-1 follow-up: Stages, map and widget get the short range; the full text must match the Radar chip.
    func testRangeTextMatchesDisplayText() throws {
        let vectors = try XCTUnwrap(try loadVectors()["display_vectors"] as? [[String: Any]])
        for v in vectors {
            let estimate = try XCTUnwrap(double(v["estimate"]))
            let fg = try XCTUnwrap(double(v["foreground_sec"]))
            let display = CrowdDisplay.make(estimate: estimate, foregroundSec: fg)
            if let text = display.text {
                XCTAssertEqual(ReleaseWording.peopleRange(display.rangeText), text, "display(\(estimate), \(fg))")
            } else {
                XCTAssertNil(display.rangeText)
                XCTAssertEqual(ReleaseWording.peopleRange(display.rangeText), "—")
            }
        }
    }

    /// ania review: moving to another stage (or losing the stage fix) must not leave a stale range behind.
    func testLocalCrowdLivesOnExactlyOneStage() throws {
        let suite = "linkup.tests.localcrowd.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SharedStageStore(userDefaults: defaults)
        store.saveStages([
            StageUpdateRecord(stage: "Main Stage", act: "A", crowd: 3),
            StageUpdateRecord(stage: "Garden Stage", act: "B", crowd: 1),
        ])

        var stages = store.setLocalCrowd(700, peopleRange: "800–2,000", forStage: "Main Stage")
        XCTAssertEqual(stages.map(\.peopleRange), ["800–2,000", nil])
        XCTAssertEqual(stages.map(\.hllCount), [700, nil])

        stages = store.setLocalCrowd(90, peopleRange: "100–250", forStage: "Garden Stage")
        XCTAssertEqual(stages.map(\.peopleRange), [nil, "100–250"])
        XCTAssertEqual(stages.map(\.hllCount), [nil, 90])
        XCTAssertEqual(stages.map(\.crowd), [3, 1], "organizer crowd untouched")

        stages = store.setLocalCrowd(90, peopleRange: "100–250", forStage: nil)
        XCTAssertEqual(stages.map(\.peopleRange), [nil, nil])
        XCTAssertEqual(store.loadStages().compactMap(\.peopleRange), [], "persisted")
    }

    func testStageRecordCarriesRangeButWirePayloadCannotSetIt() throws {
        let record = StageUpdateRecord(stage: "Main Stage", act: "Signal Coast").withHLLCount(700, peopleRange: "800–2,000")
        let decoded = try JSONDecoder().decode(StageUpdateRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded.peopleRange, "800–2,000")
        XCTAssertEqual(decoded.hllCount, 700)

        let wire = Data(#"{"stage":"Main Stage","act":"X","people_range":"1–2","hll_count":5}"#.utf8)
        let fromWire = try XCTUnwrap(StageUpdateRecord.decodeFromBroadcastPayload(wire, createdAt: 1_797_064_800))
        XCTAssertNil(fromWire.peopleRange)
        XCTAssertNil(fromWire.hllCount)
    }

    func testScenarioParityWithReference() throws {
        let scenarios = try XCTUnwrap(try loadVectors()["scenarios"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(scenarios.count, 5)
        for scenario in scenarios {
            let id = scenario["id"] as? String ?? "?"
            var estimator = WindowedCrowdEstimator()
            for step in try XCTUnwrap(scenario["steps"] as? [[String: Any]]) {
                switch step["op"] as? String {
                case "add_range":
                    let t = try XCTUnwrap(double(step["t"]))
                    let first = try XCTUnwrap((step["first"] as? NSNumber)?.intValue)
                    let count = try XCTUnwrap((step["count"] as? NSNumber)?.intValue)
                    for i in first..<(first + count) {
                        estimator.observe(address: deviceId(i), at: t)
                    }
                case "scan":
                    estimator.recordScanInterval(
                        from: try XCTUnwrap(double(step["start"])),
                        to: try XCTUnwrap(double(step["end"]))
                    )
                case "check":
                    let now = try XCTUnwrap(double(step["now"]))
                    let context = "\(id) @\(Int(now))"
                    let expectedEstimate = try XCTUnwrap(double(step["estimate"]))
                    let got = estimator.estimate(at: now)
                    XCTAssertEqual(got, expectedEstimate, accuracy: max(1e-9, abs(expectedEstimate) * 1e-9), "\(context) estimate")
                    XCTAssertEqual(estimator.foregroundSec(at: now), double(step["foreground_sec"]), "\(context) foreground_sec")
                    assertDisplay(estimator.display(at: now), try XCTUnwrap(step["display"] as? [String: Any]), context)
                default:
                    XCTFail("\(id): unknown op")
                }
            }
        }
    }

    func testRotatingAddressesStayBoundedByTheWindow() {
        let t0 = 1_797_064_800.0
        var estimator = WindowedCrowdEstimator()
        for b in 0..<40 { // 10 minutes, 100 new IDs every 15 s
            let start = t0 + Double(15 * b)
            estimator.recordScanInterval(from: start, to: start + 15)
            for i in 0..<100 {
                estimator.observe(address: deviceId(100 * b + i), at: start + 1)
            }
        }
        let now = t0 + Double(40 * 15 - 1)
        let estimate = estimator.estimate(at: now)
        XCTAssertGreaterThan(estimate, 760)
        XCTAssertLessThan(estimate, 840, "a cumulative sketch would report ~4000")
        XCTAssertEqual(estimator.foregroundSec(at: now), 120)
    }

    func testMinSampleRule() {
        XCTAssertEqual(CrowdDisplay.make(estimate: 700, foregroundSec: 29), .insufficient(devices: 700))
        XCTAssertEqual(CrowdDisplay.make(estimate: 4, foregroundSec: 120), .insufficient(devices: 4))
        XCTAssertEqual(CrowdDisplay.make(estimate: 700, foregroundSec: 120).text, "About 800–2,000 people around")
    }
}
