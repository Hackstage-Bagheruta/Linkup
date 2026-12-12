import XCTest
@testable import LinkUp

/// Task 30f6662a: attendee wording (docs/design/terminology.md).
final class ReleaseWordingTests: XCTestCase {
    func testDistanceOnlyInsideVeryCloseAndAlwaysAbout() {
        XCTAssertEqual(ReleaseWording.proximityText(band: .immediate, distanceM: 1.2), "Very close · About 1 m")
        XCTAssertEqual(ReleaseWording.proximityText(band: .immediate, distanceM: 0.2), "Very close · About 0.5 m")
        XCTAssertEqual(ReleaseWording.proximityText(band: .near, distanceM: 4.7), "Nearby")
        XCTAssertEqual(ReleaseWording.proximityText(band: .far, distanceM: 24.6), "Far")
    }

    func testProximityBandWords() {
        XCTAssertEqual(ReleaseWording.proximity(band: .immediate), "Very close")
        XCTAssertEqual(ReleaseWording.proximity(band: .near), "Nearby")
        XCTAssertEqual(ReleaseWording.proximity(band: .far), "Far")
        XCTAssertEqual(ReleaseWording.proximity(band: .outOfRange), "Not nearby")
        for band in [ProximityBucket.immediate, .near, .far, .outOfRange] {
            XCTAssertNotEqual(ReleaseWording.proximity(band: band), "Close", "CAL-2 drops the 4th word")
        }
    }

    func testRelayPath() {
        XCTAssertEqual(ReleaseWording.relayPath(relays: 0), "Connected directly")
        XCTAssertEqual(ReleaseWording.relayPath(relays: 1), "Via 1 phone")
        XCTAssertEqual(ReleaseWording.relayPath(relays: 2), "Via 2 phones")
    }

    func testCrowdEstimateIsApproximateWithClearMissingStates() {
        // CAL-1: always a range, never a single people number.
        XCTAssertEqual(ReleaseWording.peopleRange("800–2,000"), "About 800–2,000 people around")
        XCTAssertEqual(ReleaseWording.peopleRange(nil), "—")
        XCTAssertEqual(ReleaseWording.peopleRange(""), "—")
        XCTAssertEqual(ReleaseWording.peopleRange("800–2,000", bluetoothOn: false), "Crowd estimate unavailable")
        XCTAssertTrue(ReleaseWording.crowdEstimateDisclaimer.contains("not a count of people"))
    }

    func testStageWording() {
        XCTAssertEqual(ReleaseWording.queueWait(minutes: 12), "~12 min wait")
        XCTAssertEqual(ReleaseWording.crowdLevel(3), "Crowd: Crowded")
    }

    func testNoEngineeringTermsInReleaseStrings() {
        let strings = [
            ReleaseWording.proximityText(band: .immediate, distanceM: 1), ReleaseWording.proximity(band: .near),
            ReleaseWording.relayPath(relays: 2), ReleaseWording.peopleRange("800–2,000"),
            ReleaseWording.peopleRange(nil, bluetoothOn: false), ReleaseWording.crowdEstimateDisclaimer,
            ReleaseWording.queueWait(minutes: 5), ReleaseWording.crowdLevel(2), ReleaseWording.stagesFooter,
            ReleaseWording.worksOffline, ReleaseWording.officialBadge, ReleaseWording.fromOrganizers,
        ]
        for s in strings {
            for banned in ["HLL", "dBm", "Ed25519", "BLE", "hop", "hops", "peer", "peers", "STAGE_UPDATE", "LOG-v1"] {
                XCTAssertFalse(Self.containsWholeWord(s, banned), "\"\(s)\" contains \(banned)")
            }
        }
    }

    func testWholeWordMatchIgnoresTermsInsideWords() {
        XCTAssertFalse(Self.containsWholeWord("Crowd estimate unavailable", "BLE"), "unavaila-ble is not BLE")
        XCTAssertFalse(Self.containsWholeWord("Shopping area", "hop"))
        XCTAssertTrue(Self.containsWholeWord("BLE scan", "BLE"))
        XCTAssertTrue(Self.containsWholeWord("Via 2 hops", "hops"))
        XCTAssertTrue(Self.containsWholeWord("raw STAGE_UPDATE frame", "STAGE_UPDATE"))
        XCTAssertTrue(Self.containsWholeWord("export LOG-v1.", "LOG-v1"))
    }

    /// Case-insensitive match of `term` as a whole word: no letter or digit right before or after it.
    private static func containsWholeWord(_ text: String, _ term: String) -> Bool {
        let pattern = "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: term) + "(?![A-Za-z0-9])"
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
