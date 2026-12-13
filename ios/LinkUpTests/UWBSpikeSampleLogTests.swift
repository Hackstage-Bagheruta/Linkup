import XCTest

@testable import LinkUp

/// SPIKE-COPY-RESULTS (task `b3f7d823`): the `uwb_sample` LOG-v1 event — its name, its shape, its rate limit and
/// what it must never carry.
///
/// The event exists because ~25k lines per phone contained zero UWB records: a two-phone run left no
/// machine-readable trace. It also must not repeat the original problem in reverse, so the throttle is tested with a
/// real 5-second sample stream.
final class UWBSpikeSampleLogTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("uwb-sample-\(UUID().uuidString).jsonl")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    private func logger() -> EventLogger {
        EventLogger(deviceId: Data(repeating: 0x11, count: 8), fileURL: fileURL)
    }

    private func records() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text
            .split(separator: "\n")
            .compactMap { line in
                guard let lineData = line.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any]
            }
    }

    // MARK: - The name

    func testTheEventNameIsExactlyUwbSample() {
        XCTAssertEqual(LogEventName.uwbSample.rawValue, "uwb_sample")
        XCTAssertEqual(UWBSpikeSampleEvent.name, "uwb_sample")
        XCTAssertEqual(LogEventName.uwbSample.rawValue, UWBSpikeSampleEvent.name,
                       "the enum case and the documented event name must not drift apart")
    }

    func testTheEventIsAdditiveAndKeepsTheExistingNamesIntact() {
        // LOG-v1 addendum rules: a new `ev` never renames an old one, and Gate 2 ignores what it does not grade.
        XCTAssertEqual(LogEventName.radarPlot.rawValue, "radar_plot")
        XCTAssertEqual(LogEventName.hllEstimate.rawValue, "hll_estimate")
        XCTAssertEqual(LogEventName.relayStats.rawValue, "relay_stats")
        XCTAssertTrue(LogEventName.allCases.contains(.uwbSample))
    }

    // MARK: - The record

    func testTheRecordCarriesDistanceHasDirectionAndAgeAndNothingElse() throws {
        let log = logger()
        log.logUWBSample(distanceB: 187, hasDirection: true, ageMs: 3)
        log.flush()

        let records = self.records()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record["ev"] as? String, "uwb_sample")
        XCTAssertEqual(record["dev"] as? String, "1111111111111111")

        let detail = try XCTUnwrap(record["detail"] as? [String: Any])
        XCTAssertEqual(Set(detail.keys), Set(UWBSpikeSampleEvent.detailKeys),
                       "a record may carry exactly distance_cm, has_direction and age_ms")
        XCTAssertEqual(detail["distance_cm"] as? Int, 187)
        XCTAssertEqual(detail["has_direction"] as? Bool, true)
        XCTAssertEqual(detail["age_ms"] as? Int, 3)
    }

    func testTheRecordCarriesNoCoordinateNoTokenAndNoPeerId() throws {
        let log = logger()
        log.logUWBSample(distanceB: 61, hasDirection: false, ageMs: 0)
        log.flush()

        let line = try XCTUnwrap(String(data: try Data(contentsOf: fileURL), encoding: .utf8))
        XCTAssertFalse(line.contains("token"), "a discovery token must never reach the log")
        XCTAssertFalse(line.contains("linkup://"))
        XCTAssertFalse(line.contains("UWB1-"))
        for coordinate in ["lat", "lon", "latitude", "longitude", "gps", "coord"] {
            XCTAssertFalse(line.contains(coordinate), "no coordinates in a uwb_sample record")
        }
        let record = try XCTUnwrap(records().first)
        // LOG-v1 writes every key, so an absent value is an explicit JSON `null` and not a missing key.
        XCTAssertTrue(record["peer"] is NSNull, "the spike's peer is unidentified: no peer id is available or wanted")
        XCTAssertTrue(record["msg_id"] is NSNull)
        XCTAssertFalse(record["peer"] is String)
    }

    func testNoFiniteDistanceIsTheDocumentedSentinelAndNeverZero() {
        XCTAssertEqual(UWBSpikeSampleEvent.noFiniteDistance, -1)
        XCTAssertEqual(UWBSpikeSampleEvent.distanceCentimetres(nil), -1)
        XCTAssertEqual(UWBSpikeSampleEvent.distanceCentimetres(.nan), -1)
        XCTAssertEqual(UWBSpikeSampleEvent.distanceCentimetres(.infinity), -1)
        XCTAssertEqual(UWBSpikeSampleEvent.distanceCentimetres(-1), -1)
        XCTAssertNotEqual(UWBSpikeSampleEvent.distanceCentimetres(nil), 0)
    }

    func testCentimetresKeepTheScreensTwoDecimalResolution() {
        XCTAssertEqual(UWBSpikeSampleEvent.distanceCentimetres(1.87), 187)
        XCTAssertEqual(UWBSpikeSampleEvent.distanceCentimetres(0.5), 50)
        XCTAssertEqual(UWBSpikeSampleEvent.distanceCentimetres(0), 0, "a real zero is a real measurement")
        XCTAssertEqual(UWBSpikeSampleEvent.distanceCentimetres(5), 500)
    }

    // MARK: - The rate limit

    func testTheFirstSampleIsAlwaysWritten() {
        var limit = UWBSpikeSampleRateLimit()
        XCTAssertTrue(limit.admit(sampledAt: 100, hasDirection: false))
        XCTAssertEqual(limit.emittedCount, 1)
    }

    func testAFiveSecondStreamWritesAtMostSixRecords() {
        // 51 samples at 10 Hz for 5 s with a steady `hasDirection`: the first sample, then at most one per second.
        var limit = UWBSpikeSampleRateLimit()
        var admitted = 0
        for step in 0...50 {
            if limit.admit(sampledAt: Double(step) * 0.1, hasDirection: true) { admitted += 1 }
        }
        XCTAssertLessThanOrEqual(admitted, 6)
        XCTAssertGreaterThanOrEqual(admitted, 5, "one per second is the floor; only a boundary sample may slip")
        XCTAssertEqual(limit.emittedCount, admitted)
    }

    func testOneRecordPerWholeSecondOnACleanClock() {
        var limit = UWBSpikeSampleRateLimit()
        var admitted = 0
        for second in 0...5 {
            if limit.admit(sampledAt: Double(second), hasDirection: true) { admitted += 1 }
        }
        XCTAssertEqual(admitted, 6, "0, 1, 2, 3, 4, 5 s — the boundary is inclusive")
    }

    func testATenMinuteRunStaysInTheHundredsNotTheThousands() {
        // 10 minutes at 10 Hz = 6000 samples; one per second plus the first is ~601 records, not 6000.
        var limit = UWBSpikeSampleRateLimit()
        var admitted = 0
        for step in 0...(10 * 60 * 10) {
            if limit.admit(sampledAt: Double(step) * 0.1, hasDirection: true) { admitted += 1 }
        }
        XCTAssertLessThanOrEqual(admitted, 602)
        XCTAssertLessThan(admitted, 6000)
    }

    func testAFlipIsWrittenImmediatelyEvenInsideTheSecond() {
        var limit = UWBSpikeSampleRateLimit()
        XCTAssertTrue(limit.admit(sampledAt: 1.0, hasDirection: false))
        XCTAssertFalse(limit.admit(sampledAt: 1.1, hasDirection: false))
        XCTAssertTrue(limit.admit(sampledAt: 1.2, hasDirection: true), "the direction appearing is the finding")
        XCTAssertFalse(limit.admit(sampledAt: 1.3, hasDirection: true))
        XCTAssertTrue(limit.admit(sampledAt: 1.4, hasDirection: false), "and so is the direction going away")
        XCTAssertEqual(limit.emittedCount, 3)
    }

    func testEveryDirectionFlipIsWrittenByDesign() {
        var limit = UWBSpikeSampleRateLimit()
        var admitted = 0
        for step in 0...50 {
            // Every sample flips: this is the one case the throttle deliberately does not hold back, and it is
            // still bounded by the sample rate rather than by the clock.
            if limit.admit(sampledAt: Double(step) * 0.1, hasDirection: step % 2 == 0) { admitted += 1 }
        }
        XCTAssertEqual(admitted, 51, "a flip is a finding: every flip is written, by design")
    }

    func testResetMakesTheNextSampleTheFirstOfASession() {
        var limit = UWBSpikeSampleRateLimit()
        XCTAssertTrue(limit.admit(sampledAt: 10, hasDirection: false))
        XCTAssertFalse(limit.admit(sampledAt: 10.5, hasDirection: false))
        limit.reset()
        XCTAssertEqual(limit.emittedCount, 0)
        XCTAssertTrue(limit.admit(sampledAt: 10.6, hasDirection: false))
    }

    func testAClockThatStepsBackwardsSuppressesRatherThanBursts() {
        var limit = UWBSpikeSampleRateLimit()
        XCTAssertTrue(limit.admit(sampledAt: 100, hasDirection: true))
        XCTAssertFalse(limit.admit(sampledAt: 50, hasDirection: true), "a backwards clock must not emit")
        XCTAssertFalse(limit.admit(sampledAt: 50.5, hasDirection: true))
        XCTAssertTrue(limit.admit(sampledAt: 101, hasDirection: true))
    }
}
