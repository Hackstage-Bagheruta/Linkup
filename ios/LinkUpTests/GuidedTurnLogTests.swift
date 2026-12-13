import XCTest

@testable import LinkUp

/// UWB-GUIDED-TURN instrumentation (DEBUG only): the four events that make the next field run numbers instead of
/// impressions — `prompt_state_changed`, `turn_accumulated_deg`, `arrow_obtained`, `arrow_invalidated`.
///
/// Each is additive under the `relay_stats`/`radar_plot` addendum rules (Gate 2 ignores an `ev` it does not grade),
/// each is written from product code that only exists in a DEBUG build, and NONE of them may carry a coordinate or a
/// peer identifier — which is asserted on a real serialised JSONL line, not on the source.
final class GuidedTurnLogTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("guided-turn-\\(UUID().uuidString).jsonl")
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

    // MARK: - Names

    func testTheEventNamesAreExactlyTheFourTheFieldRunGreps() {
        XCTAssertEqual(LogEventName.promptStateChanged.rawValue, "prompt_state_changed")
        XCTAssertEqual(LogEventName.turnAccumulatedDeg.rawValue, "turn_accumulated_deg")
        XCTAssertEqual(LogEventName.arrowObtained.rawValue, "arrow_obtained")
        XCTAssertEqual(LogEventName.arrowInvalidated.rawValue, "arrow_invalidated")
    }

    func testTheEventsAreAdditiveAndRenameNothing() {
        // LOG-v1 addendum: a new `ev` never renames an old one.
        XCTAssertEqual(LogEventName.uwbSample.rawValue, "uwb_sample")
        XCTAssertEqual(LogEventName.velocitySample.rawValue, "velocity_sample")
        XCTAssertEqual(LogEventName.relayStats.rawValue, "relay_stats")
        XCTAssertEqual(LogEventName.radarPlot.rawValue, "radar_plot")
        for name in [LogEventName.promptStateChanged, .turnAccumulatedDeg, .arrowObtained, .arrowInvalidated] {
            XCTAssertTrue(LogEventName.allCases.contains(name))
        }
    }

    func testTheDetailKeysArePinned() {
        // A renamed key silently breaks the field run's grep instead of failing anything, so it is a test.
        XCTAssertEqual(EventLogger.GuidedTurnLogEvent.stateKey, "state")
        XCTAssertEqual(EventLogger.GuidedTurnLogEvent.degreesKey, "deg")
        XCTAssertEqual(EventLogger.GuidedTurnLogEvent.bearingKey, "bearing")
        XCTAssertEqual(EventLogger.GuidedTurnLogEvent.sigmaKey, "sigma")
        XCTAssertEqual(EventLogger.GuidedTurnLogEvent.travelKey, "travel_cm")
        XCTAssertEqual(EventLogger.GuidedTurnLogEvent.reasonKey, "reason")
    }

    // MARK: - Records

    func testPromptStateChangedCarriesTheStateNameAndNoPeer() throws {
        let log = logger()
        log.logPromptStateChanged(TurnGuidance.Phase.turning.rawValue, nowMs: 1_000)
        log.flush()

        let line = try XCTUnwrap(records().first)
        XCTAssertEqual(line["ev"] as? String, "prompt_state_changed")
        XCTAssertEqual(line["peer"] as? String, nil, "no peer identifier in this event")
        let detail = try XCTUnwrap(line["detail"] as? [String: Any])
        XCTAssertEqual(Set(detail.keys), ["state"])
        XCTAssertEqual(detail["state"] as? String, "turning")
    }

    func testTurnAccumulatedDegIsAWholeNumberOfDegrees() throws {
        let log = logger()
        log.logTurnAccumulatedDeg(44.6, nowMs: 2_000)
        log.logTurnAccumulatedDeg(-89.5, nowMs: 3_000)
        log.flush()

        let lines = records()
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual((lines[0]["detail"] as? [String: Any])?["deg"] as? Int, 45)
        XCTAssertEqual((lines[1]["detail"] as? [String: Any])?["deg"] as? Int, -90,
                       "a left turn is negative: the sign is the only way to tell a 90° left from a 90° right")
    }

    func testArrowObtainedCarriesBearingSigmaAndTravelInCentimetres() throws {
        let log = logger()
        log.logArrowObtained(bearingDeg: 137.4, sigmaDeg: 8.6, travelM: 2.14, nowMs: 4_000)
        log.flush()

        let line = try XCTUnwrap(records().first)
        XCTAssertEqual(line["ev"] as? String, "arrow_obtained")
        XCTAssertEqual(line["peer"] as? String, nil)
        let detail = try XCTUnwrap(line["detail"] as? [String: Any])
        XCTAssertEqual(Set(detail.keys), ["bearing", "sigma", "travel_cm"])
        XCTAssertEqual(detail["bearing"] as? Int, 137)
        XCTAssertEqual(detail["sigma"] as? Int, 9)
        XCTAssertEqual(detail["travel_cm"] as? Int, 214,
                       "centimetres, because LogDetailValue has no double and whole metres erase the 3 m budget")
    }

    func testArrowInvalidatedCarriesTheRuleThatFired() throws {
        let log = logger()
        log.logArrowInvalidated(reason: BearingLatch.Invalidation.ttlExpired.rawValue, nowMs: 5_000)
        log.flush()

        let line = try XCTUnwrap(records().first)
        XCTAssertEqual(line["ev"] as? String, "arrow_invalidated")
        let detail = try XCTUnwrap(line["detail"] as? [String: Any])
        XCTAssertEqual(Set(detail.keys), ["reason"])
        XCTAssertEqual(detail["reason"] as? String, "ttl_expired")
        // Every reason the latch can produce is a value the log can carry.
        XCTAssertEqual(Set(BearingLatch.Invalidation.allCases.map(\.rawValue)),
                       ["peer_changed", "distance_jumped", "ttl_expired", "travelled", "bearing_changed",
                        "walker_stopped"])
    }

    func testAWholeRunCarriesNoCoordinateAndNoIdentifier() throws {
        // One line per event, as a field run would write them, then a scan of everything that reached the file.
        let log = logger()
        log.logPromptStateChanged("walking", nowMs: 1_000)
        log.logTurnAccumulatedDeg(90, nowMs: 2_000)
        log.logArrowObtained(bearingDeg: 12, sigmaDeg: 9, travelM: 2.0, nowMs: 3_000)
        log.logArrowInvalidated(reason: "travelled", nowMs: 4_000)
        log.flush()

        let text = try String(contentsOf: fileURL, encoding: .utf8)
        // Substring-matching the WHOLE file would flag this suite's own `turn_accumulated_deg` ("accumuLATed"), so the
        // check is on the keys a coordinate could hide under and on the value types that could hold one.
        for forbiddenKey in ["lat", "lon", "latitude", "longitude", "coord", "token", "user_id", "peer_id"] {
            XCTAssertFalse(text.lowercased().contains("\"\(forbiddenKey)"),
                           "no key may look like \(forbiddenKey): \(text)")
        }
        XCTAssertEqual(records().compactMap { $0["peer"] as? String }.count, 0, "no peer identifier is written")
        for line in records() {
            let detail = try XCTUnwrap(line["detail"] as? [String: Any])
            for (key, value) in detail {
                XCTAssertTrue(value is Int || value is String || value is Bool || value is [String],
                              "unexpected detail value type for \(key): \(type(of: value)) — a float could be a "
                              + "coordinate")
            }
        }
    }
}
