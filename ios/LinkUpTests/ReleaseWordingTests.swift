import XCTest
@testable import LinkUp

/// Task 30f6662a: attendee wording (docs/design/terminology.md).
final class ReleaseWordingTests: XCTestCase {
    func testDistanceIsAlwaysAboutAndWholeMetres() {
        XCTAssertEqual(ReleaseWording.aboutDistance(meters: 3.4), "About 3 m")
        XCTAssertEqual(ReleaseWording.aboutDistance(meters: 0.2), "About 1 m")
        XCTAssertEqual(ReleaseWording.aboutDistance(meters: 24.6), "About 25 m")
        XCTAssertEqual(ReleaseWording.aboutDistance(meters: .infinity), "Distance unknown")
    }

    func testProximityBuckets() {
        XCTAssertEqual(ReleaseWording.proximity(meters: 0.8), "Very close")
        XCTAssertEqual(ReleaseWording.proximity(meters: 3), "Close")
        XCTAssertEqual(ReleaseWording.proximity(meters: 8), "Nearby")
        XCTAssertEqual(ReleaseWording.proximity(meters: 20), "Far")
    }

    func testRelayPath() {
        XCTAssertEqual(ReleaseWording.relayPath(relays: 0), "Connected directly")
        XCTAssertEqual(ReleaseWording.relayPath(relays: 1), "Via 1 phone")
        XCTAssertEqual(ReleaseWording.relayPath(relays: 2), "Via 2 phones")
    }

    func testCrowdEstimateIsApproximateWithClearMissingStates() {
        XCTAssertEqual(ReleaseWording.peopleAround(12), "About 12 people around")
        XCTAssertEqual(ReleaseWording.peopleAround(0), "No one detected yet")
        XCTAssertEqual(ReleaseWording.peopleAround(nil), "No one detected yet")
        XCTAssertEqual(ReleaseWording.peopleAround(12, bluetoothOn: false), "Crowd estimate unavailable")
        XCTAssertTrue(ReleaseWording.crowdEstimateDisclaimer.contains("not a count of people"))
    }

    func testStageWording() {
        XCTAssertEqual(ReleaseWording.queueWait(minutes: 12), "~12 min wait")
        XCTAssertEqual(ReleaseWording.crowdLevel(3), "Crowd: Crowded")
    }

    func testNoEngineeringTermsInReleaseStrings() {
        let strings = [
            ReleaseWording.aboutDistance(meters: 3), ReleaseWording.proximity(meters: 3),
            ReleaseWording.relayPath(relays: 2), ReleaseWording.peopleAround(5),
            ReleaseWording.peopleAround(5, bluetoothOn: false), ReleaseWording.crowdEstimateDisclaimer,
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
