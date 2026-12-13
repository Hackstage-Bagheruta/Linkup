import Foundation
import XCTest
@testable import LinkUp

/// PIN-1: replays core/meet/traces/pin_vectors.json (docs/spec/PIN-1.md) — every group, every case.
final class PinLinkTests: XCTestCase {
    private func loadVectors() throws -> [String: Any] {
        // #filePath = <repo>/ios/LinkUpTests/PinLinkTests.swift
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("core/meet/traces/pin_vectors.json")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func defaultNow() throws -> Double {
        let c = try XCTUnwrap(try loadVectors()["constants"] as? [String: Any])
        return try XCTUnwrap((c["now"] as? NSNumber)?.doubleValue)
    }

    /// JSON null (or a missing key) → NaN / nil, as the reference sees a non-number.
    private func number(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? .nan }
    private func optionalNumber(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

    private func fix(_ f: [String: Any]) -> PinLink.Fix {
        PinLink.Fix(lat: number(f["lat"]), lon: number(f["lon"]), accM: number(f["accM"]), t: number(f["t"]))
    }

    func testConstantsMatchVectors() throws {
        let c = try XCTUnwrap(try loadVectors()["constants"] as? [String: Any])
        XCTAssertEqual(c["pin_scheme"] as? String, PinLink.pinScheme)
        XCTAssertEqual(c["request_line"] as? String, PinLink.requestLine)
        XCTAssertEqual(c["decline_line"] as? String, PinLink.declineLine)
        XCTAssertEqual(c["max_message_bytes"] as? Int, PinLink.maxMessageBytes)
        XCTAssertEqual(c["max_message_bytes"] as? Int, MeetLink.maxMessageBytes)
        XCTAssertEqual(c["min_acc_m"] as? Int, PinLink.minAccM)
        XCTAssertEqual(c["max_acc_m"] as? Int, PinLink.maxAccM)
        XCTAssertEqual((c["max_t"] as? NSNumber)?.int64Value, PinLink.maxT)
        XCTAssertEqual(optionalNumber(c["ttl_sec"]), PinLink.ttlSec)
        XCTAssertEqual(optionalNumber(c["future_skew_sec"]), PinLink.futureSkewSec)
        XCTAssertEqual(optionalNumber(c["arrived_m"]), PinLink.arrivedM)
        XCTAssertEqual(optionalNumber(c["ble_handoff_m"]), PinLink.bleHandoffM)
        let labels = try XCTUnwrap(c["labels"] as? [String: String])
        XCTAssertEqual(labels["expired"], PinLink.Labels.expired)
        XCTAssertEqual(labels["future"], PinLink.Labels.future)
        XCTAssertEqual(labels["noFix"], PinLink.Labels.noFix)
    }

    /// Sender: exact message bytes, the line is never cut and parses back as a card.
    func testFormatVectors() throws {
        let now = try defaultNow()
        let cases = try XCTUnwrap(try loadVectors()["format"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 21)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let input = try XCTUnwrap(v["input"] as? [String: Any])
            let expected = try XCTUnwrap(v["expected"] as? [String: Any])
            let sentence = try XCTUnwrap(input["sentence"] as? String, id)
            let out: LinkLineCodec.Composed
            switch try XCTUnwrap(input["kind"] as? String, id) {
            case "pin":
                out = try PinLink.formatPinMessage(sentence: sentence, fix: fix(try XCTUnwrap(input["fix"] as? [String: Any])),
                                                   now: optionalNumber(input["now"]) ?? now)
            case "request":
                out = PinLink.formatRequestMessage(sentence: sentence)
            default:
                out = PinLink.formatDeclineMessage(sentence: sentence)
            }
            XCTAssertEqual(out.message, expected["message"] as? String, id)
            XCTAssertEqual(out.bytes, expected["bytes"] as? Int, id)
            XCTAssertEqual(out.truncated, expected["truncated"] as? Bool, id)
            XCTAssertLessThanOrEqual(out.bytes, PinLink.maxMessageBytes, id)
            XCTAssertNotNil(PinLink.parse(out.message), "\(id): own message parses back")
        }
    }

    /// The refusal reason a sender must produce (§2.2).
    func testFormatErrorVectors() throws {
        let now = try defaultNow()
        let cases = try XCTUnwrap(try loadVectors()["format_errors"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 10)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let input = try XCTUnwrap(v["input"] as? [String: Any])
            let expected = try XCTUnwrap((v["expected"] as? [String: Any])?["error"] as? String)
            XCTAssertThrowsError(try PinLink.formatPinLine(fix(try XCTUnwrap(input["fix"] as? [String: Any])),
                                                           now: optionalNumber(input["now"]) ?? now), id) { error in
                XCTAssertEqual((error as? PinLink.FormatError)?.rawValue, expected, id)
            }
        }
    }

    /// Receiver: a card only for an exact last line (and, for a pin, inside a venue); otherwise plain text.
    func testParseVectors() throws {
        let cases = try XCTUnwrap(try loadVectors()["parse"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 37)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let text = try XCTUnwrap(v["text"] as? String)
            let expected = try XCTUnwrap(v["expected"] as? [String: Any])
            let parsed = PinLink.parse(text)
            if expected["card"] as? Bool == true {
                let p = try XCTUnwrap(parsed, id)
                XCTAssertEqual(p.kind.rawValue, expected["kind"] as? String, id)
                XCTAssertEqual(p.sentence, expected["sentence"] as? String, id)
                if p.kind == .pin {
                    let pin = try XCTUnwrap(p.pin, id)
                    XCTAssertEqual(pin.lat, expected["lat"] as? String, id)
                    XCTAssertEqual(pin.lon, expected["lon"] as? String, id)
                    XCTAssertEqual(pin.acc, expected["acc"] as? Int, id)
                    XCTAssertEqual(pin.t, (expected["t"] as? NSNumber)?.int64Value, id)
                    XCTAssertEqual(pin.venueId, expected["venueId"] as? String, id)
                } else {
                    XCTAssertNil(p.pin, "\(id): request / decline carry no coordinates")
                }
            } else {
                XCTAssertNil(parsed, id)
                XCTAssertNil(PinLink.previewText(text), "\(id): plain text shown unchanged")
            }
        }
    }

    /// fresh / expired / future, both boundaries inclusive on the fresh side.
    func testStatusVectors() throws {
        let cases = try XCTUnwrap(try loadVectors()["status"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 6)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let input = try XCTUnwrap(v["input"] as? [String: Any])
            let t = try XCTUnwrap((input["t"] as? NSNumber)?.int64Value, id)
            let status = PinLink.status(t: t, now: number(input["now"]))
            XCTAssertEqual(status.rawValue, (v["expected"] as? [String: Any])?["status"] as? String, id)
        }
    }

    /// pinGuidance: state, rounded bearing (true north), rounded distance and label, exactly.
    func testGuidanceVectors() throws {
        let cases = try XCTUnwrap(try loadVectors()["guidance"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 24)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let input = try XCTUnwrap(v["input"] as? [String: Any])
            let expected = try XCTUnwrap(v["expected"] as? [String: Any])
            let pin = try (input["pin"] as? [String: Any]).map { p in
                PinLink.Pin(lat: try XCTUnwrap(p["lat"] as? String), lon: try XCTUnwrap(p["lon"] as? String),
                            acc: try XCTUnwrap(p["acc"] as? Int), t: try XCTUnwrap((p["t"] as? NSNumber)?.int64Value),
                            venueId: nil)
            }
            let g = PinLink.guidance(ownLat: optionalNumber(input["ownLat"]), ownLon: optionalNumber(input["ownLon"]),
                                     ownAccM: optionalNumber(input["ownAccM"]), pin: pin,
                                     now: optionalNumber(input["now"]) ?? .nan)
            XCTAssertEqual(g.state.rawValue, expected["state"] as? String, id)
            XCTAssertEqual(g.bearingDeg, optionalNumber(expected["bearingDeg"]), id)
            XCTAssertEqual(g.distanceM, optionalNumber(expected["distanceM"]), id)
            XCTAssertEqual(g.bleCloseRange, expected["bleCloseRange"] as? Bool, id)
            XCTAssertEqual(g.label, expected["label"] as? String, id)
        }
    }

    /// Pure helpers at EXACT ties (the guidance group avoids ties): half away from zero, inclusive arrived and BLE (d == 15).
    func testRoundingVectors() throws {
        let cases = try XCTUnwrap(try loadVectors()["rounding"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 21)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let input = try XCTUnwrap(v["input"] as? [String: Any])
            let expected = try XCTUnwrap(v["expected"] as? [String: Any])
            switch try XCTUnwrap(v["fn"] as? String, id) {
            case "distance":
                let rounded = PinLink.roundDistanceM(number(input["d"]))
                XCTAssertEqual(rounded, optionalNumber(expected["distanceM"]), id)
                XCTAssertEqual(PinLink.formatDistance(rounded), expected["text"] as? String, id)
            case "bearing":
                XCTAssertEqual(PinLink.roundBearingDeg(number(input["b"])), optionalNumber(expected["bearingDeg"]), id)
            case "arrived":
                XCTAssertEqual(PinLink.isArrived(d: number(input["d"])), expected["arrived"] as? Bool, id)
            case "ble_close":
                XCTAssertEqual(PinLink.isArrived(d: number(input["d"])), expected["arrived"] as? Bool, id)
                XCTAssertEqual(PinLink.isBleClose(d: number(input["d"])), expected["bleCloseRange"] as? Bool, id)
            default:
                XCTFail("\(id): unknown fn")
            }
        }
    }

    /// A non-finite clock fails closed: "Pin expired", never an arrow (§5).
    func testNonFiniteNowFailsClosed() throws {
        let pin = try XCTUnwrap(PinLink.parse("linkup://pin?lat=43.964269&lon=28.642998&acc=12&t=1786492795")?.pin)
        let g = PinLink.guidance(ownLat: 43.954269, ownLon: 28.642998, ownAccM: 5, pin: pin, now: .nan)
        XCTAssertEqual(g.state, .expired)
        XCTAssertEqual(g.label, PinLink.Labels.expired)
        XCTAssertNil(g.bearingDeg)
    }

    /// The compass keeps the friend's latest FRESH pin: largest t, a tie goes to the later message.
    func testLatestFreshPinSelection() {
        let now = 1_786_492_800.0
        let older = "a\nlinkup://pin?lat=43.964269&lon=28.642998&acc=12&t=1786492700"
        let newer = "b\nlinkup://pin?lat=43.961921&lon=28.647915&acc=6&t=1786492790"
        let tieLater = "c\nlinkup://pin?lat=43.964000&lon=28.642000&acc=6&t=1786492790"
        let expired = "d\nlinkup://pin?lat=43.964269&lon=28.642998&acc=12&t=1786485600"
        let future = "e\nlinkup://pin?lat=43.964269&lon=28.642998&acc=12&t=1786499999"
        XCTAssertEqual(PinLink.latestFreshPin(in: [newer, older, expired, future], now: now)?.sentence, "b")
        XCTAssertEqual(PinLink.latestFreshPin(in: [older, newer, tieLater], now: now)?.sentence, "c")
        XCTAssertNil(PinLink.latestFreshPin(in: [expired, future, "hello"], now: now))
    }

    /// Previews never show the link line.
    func testPreviewHidesLinkLine() {
        XCTAssertEqual(PinLink.previewText("Here I am\nlinkup://pin?lat=43.964269&lon=28.642998&acc=12&t=1786492795"),
                       "Here I am")
        XCTAssertEqual(PinLink.previewText("linkup://pin?lat=43.964269&lon=28.642998&acc=12&t=1786492795"), "Location pin")
        XCTAssertEqual(PinLink.previewText("linkup://pinreq"), "Location request")
        XCTAssertEqual(PinLink.previewText("linkup://pinreq?decline"), "Declined")
        XCTAssertNil(PinLink.previewText("Where?\nlinkup://pinreq?"))
    }

    /// Find screen / dial with a pin: arrow = bearing − true heading, only with a usable compass; arrived, expired
    /// and no-fix never draw an arrow.
    func testPinFindScreenGating() {
        let arrow = PinLink.Guidance(state: .arrow, bearingDeg: 90, distanceM: 240, label: "240 m away")
        XCTAssertEqual(PinFindScreen.make(arrow, headingDeg: 30, headingAccuracyDeg: 5), .arrow(deg: 60, label: "240 m away"))
        XCTAssertEqual(PinFindScreen.make(arrow, headingDeg: 120, headingAccuracyDeg: nil), .arrow(deg: 330, label: "240 m away"))
        XCTAssertEqual(PinFindScreen.make(arrow, headingDeg: .nan, headingAccuracyDeg: 5), .noDirection(label: "240 m away"))
        XCTAssertEqual(PinFindScreen.make(arrow, headingDeg: 30, headingAccuracyDeg: 90), .noDirection(label: "240 m away"))
        let arrived = PinLink.Guidance(state: .arrived, bearingDeg: nil, distanceM: 8, label: "You're there (~8 m)")
        XCTAssertEqual(PinFindScreen.make(arrived, headingDeg: 0, headingAccuracyDeg: 5), .arrived(label: "You're there (~8 m)"))
        let expired = PinLink.Guidance(state: .expired, bearingDeg: nil, distanceM: nil, label: PinLink.Labels.expired)
        XCTAssertEqual(PinFindScreen.make(expired, headingDeg: 0, headingAccuracyDeg: 5), .unavailable(label: "Pin expired"))

        let dial = CompassDialModel.make(findFriendName: "Ana", pinScreen: .arrow(deg: 60, label: "240 m away"))
        XCTAssertEqual(dial.arrowDeg, 60)
        XCTAssertEqual(dial.caption, "240 m away")
        XCTAssertNil(CompassDialModel.make(findFriendName: "Ana", pinScreen: .arrived(label: "You're there (~8 m)")).arrowDeg)
        XCTAssertNil(CompassDialModel.make(findFriendName: "Ana", pinScreen: .unavailable(label: "Pin expired")).arrowDeg)
    }

    /// Compass tab friend list: "Pin · <dist> away · <age>".
    func testFriendListLine() throws {
        let pin = try XCTUnwrap(PinLink.parse("linkup://pin?lat=43.964269&lon=28.642998&acc=12&t=1786492680")?.pin)
        let arrow = PinLink.Guidance(state: .arrow, bearingDeg: 0, distanceM: 240, label: "240 m away")
        XCTAssertEqual(PinWording.friendListLine(guidance: arrow, pin: pin, now: 1_786_492_800), "Pin · 240 m away · 2 min ago")
        let noFix = PinLink.Guidance(state: .noFix, bearingDeg: nil, distanceM: nil, label: PinLink.Labels.noFix)
        XCTAssertEqual(PinWording.friendListLine(guidance: noFix, pin: pin, now: 1_786_492_700), "Pin · just now")
    }

    /// Direct GPS-to-Pin compass arrow + close-range Bluetooth handoff (<= 15 m).
    func testDirectPinNavArrowAndCloseBleHandoff() throws {
        let now = 1_786_492_800.0
        let pin = try XCTUnwrap(PinLink.parse("linkup://pin?lat=43.964269&lon=28.642998&acc=25&t=1786492790")?.pin)

        // ~111 m south of pin -> arrow points North (bearing ~0°); facing 30° -> screen angle ~330°; BLE NOT active.
        let far = DirectPinNav.make(ownLat: 43.963269, ownLon: 28.642998, pin: pin, headingDeg: 30, now: now)
        guard case .arrow(let farDeg, let farLabel) = far.screen else {
            return XCTFail("Expected direct arrow at ~111 m, got \(far.screen)")
        }
        XCTAssertEqual(farDeg, 330, accuracy: 2.0)
        XCTAssertEqual(farLabel, "~110 m away")
        XCTAssertFalse(far.bleCloseRange, "BLE handoff must stay inactive beyond 15 m")
        let farDial = CompassDialModel.make(findFriendName: "Ana", directPin: far, bleNearby: true)
        XCTAssertEqual(farDial.caption, "~110 m away", "Far dial must not show Bluetooth nearby")

        // ~10 m south of pin (<= 15 m, > 3 m) -> STILL shows arrow even though pin.acc=25, AND activates BLE handoff.
        let close = DirectPinNav.make(ownLat: 43.964179, ownLon: 28.642998, pin: pin, headingDeg: 0, now: now)
        guard case .arrow(let closeDeg, let closeLabel) = close.screen else {
            return XCTFail("Expected direct arrow at ~10 m, got \(close.screen)")
        }
        XCTAssertEqual(closeDeg, 0, accuracy: 2.0)
        XCTAssertEqual(closeLabel, "~10 m away")
        XCTAssertTrue(close.bleCloseRange, "BLE handoff activates within 15 m")
        let closeDial = CompassDialModel.make(findFriendName: "Ana", directPin: close, bleNearby: true)
        XCTAssertEqual(closeDial.caption, "~10 m away · Bluetooth nearby")

        // <= 3 m -> arrived + BLE active.
        let here = DirectPinNav.make(ownLat: 43.964260, ownLon: 28.642998, pin: pin, headingDeg: 0, now: now)
        guard case .arrived = here.screen else {
            return XCTFail("Expected arrived within 3 m, got \(here.screen)")
        }
        XCTAssertTrue(here.bleCloseRange)

        // Missing own fix -> unavailable, BLE off.
        let noFix = DirectPinNav.make(ownLat: nil, ownLon: nil, pin: pin, headingDeg: 0, now: now)
        XCTAssertEqual(noFix.screen, .unavailable(label: PinLink.Labels.noFix))
        XCTAssertFalse(noFix.bleCloseRange)
    }
}
