import Foundation
import XCTest
@testable import LinkUp

/// MEET-1 (584a9bee): replays core/meet/traces/meet_link_vectors.json (docs/spec/MEET-1.md).
final class MeetLinkTests: XCTestCase {
    private func loadVectors() throws -> [String: Any] {
        // #filePath = <repo>/ios/LinkUpTests/MeetLinkTests.swift
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("core/meet/traces/meet_link_vectors.json")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testConstantsMatchVectors() throws {
        let c = try XCTUnwrap(try loadVectors()["constants"] as? [String: Any])
        XCTAssertEqual(c["scheme"] as? String, MeetLink.scheme)
        XCTAssertEqual(c["max_message_bytes"] as? Int, MeetLink.maxMessageBytes)
        XCTAssertEqual(c["max_message_bytes"] as? Int, BLEConstants.maxMsgPayloadSize)
        XCTAssertEqual(c["ellipsis"] as? String, MeetLink.ellipsis)
        let bbox = try XCTUnwrap(c["bbox"] as? [String: Double])
        XCTAssertEqual(bbox["minLat"], MeetLink.festivalBounds.minLat)
        XCTAssertEqual(bbox["maxLat"], MeetLink.festivalBounds.maxLat)
        XCTAssertEqual(bbox["minLon"], MeetLink.festivalBounds.minLon)
        XCTAssertEqual(bbox["maxLon"], MeetLink.festivalBounds.maxLon)
    }

    /// Format round trip + byte limit: exact message bytes, the link is never cut and parses back.
    func testFormatVectors() throws {
        let cases = try XCTUnwrap(try loadVectors()["format"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 9)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let input = try XCTUnwrap(v["input"] as? [String: Any])
            let expected = try XCTUnwrap(v["expected"] as? [String: Any])
            let out = try MeetLink.formatMessage(
                sentence: try XCTUnwrap(input["sentence"] as? String),
                poiId: try XCTUnwrap(input["poi"] as? String),
                latitude: try XCTUnwrap(input["lat"] as? Double),
                longitude: try XCTUnwrap(input["lon"] as? Double)
            )
            XCTAssertEqual(out.message, expected["message"] as? String, id)
            XCTAssertEqual(out.bytes, expected["bytes"] as? Int, id)
            XCTAssertEqual(out.truncated, expected["truncated"] as? Bool, id)
            XCTAssertLessThanOrEqual(out.bytes, MeetLink.maxMessageBytes, id)

            let parsed = try XCTUnwrap(MeetLink.parse(out.message), id)
            XCTAssertEqual(parsed.place.poiId, input["poi"] as? String, id)
        }
    }

    /// Bounds rejection and invalid ids on the sending side.
    func testFormatErrorVectors() throws {
        let cases = try XCTUnwrap(try loadVectors()["format_errors"] as? [[String: Any]])
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let input = try XCTUnwrap(v["input"] as? [String: Any])
            let expected = try XCTUnwrap((v["expected"] as? [String: Any])?["error"] as? String)
            XCTAssertThrowsError(try MeetLink.formatLink(
                poiId: try XCTUnwrap(input["poi"] as? String),
                latitude: try XCTUnwrap(input["lat"] as? Double),
                longitude: try XCTUnwrap(input["lon"] as? Double)
            ), id) { error in
                XCTAssertEqual(error as? MeetLink.FormatError, expected == "invalid_poi" ? .invalidPoi : .outOfBounds, id)
            }
        }
    }

    /// Receiving side: card only for an exact, in-bounds last line; otherwise plain text.
    func testParseVectors() throws {
        let cases = try XCTUnwrap(try loadVectors()["parse"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 15)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let text = try XCTUnwrap(v["text"] as? String)
            let expected = try XCTUnwrap(v["expected"] as? [String: Any])
            let parsed = MeetLink.parse(text)
            if expected["card"] as? Bool == true {
                let p = try XCTUnwrap(parsed, id)
                XCTAssertEqual(p.sentence, expected["sentence"] as? String, id)
                XCTAssertEqual(p.place.poiId, expected["poiId"] as? String, id)
                XCTAssertEqual(p.place.lat, expected["lat"] as? String, id)
                XCTAssertEqual(p.place.lon, expected["lon"] as? String, id)
            } else {
                XCTAssertNil(parsed, id)
                XCTAssertEqual(MeetLink.displayText(text), text, "\(id): plain text shown unchanged")
            }
        }
    }

    /// The link line is hidden in the bubble, the conversation list and notifications.
    func testLinkLineIsHidden() {
        let text = "Meet at Main Stage?\nlinkup://meet?poi=stage-main&lat=43.965850&lon=28.643050"
        XCTAssertEqual(MeetLink.displayText(text), "Meet at Main Stage?")
        XCTAssertEqual(MeetLink.previewText(text), "Meet at Main Stage?")
        XCTAssertFalse(MeetLink.previewText(text).contains("linkup://"))
        let linkOnly = "linkup://meet?poi=stage-main&lat=43.965850&lon=28.643050"
        XCTAssertEqual(MeetLink.displayText(linkOnly), "")
        XCTAssertEqual(MeetLink.previewText(linkOnly), "Meeting point")
        let outside = "Meet\nlinkup://meet?poi=stage-main&lat=44.426800&lon=26.102500"
        XCTAssertEqual(MeetLink.previewText(outside), outside, "out of bounds: link stays visible")
    }

    /// Every bundled map feature can be sent as a link (ids valid, centroids inside the festival bounds).
    func testEveryBundledFeatureIsSendable() throws {
        let doc = try FestivalMapDocument.loadBundled(bundle: Bundle(for: AppState.self))
        XCTAssertFalse(doc.features.isEmpty)
        for feature in doc.features {
            XCTAssertNotNil(MeetLink.Target(feature: feature), feature.id)
        }
    }

    /// The preview renders off the main thread (requested from the main actor) and is cached per message,
    /// appearance and display scale.
    @MainActor
    func testSnapshotRendersOffMainAndIsCached() async throws {
        XCTAssertTrue(Thread.isMainThread)
        let place = try XCTUnwrap(MeetLink.parse("x\nlinkup://meet?poi=stage-main&lat=43.965850&lon=28.643050")).place
        let snapshotter = MeetMapSnapshotter()
        let key = MeetMapSnapshotter.Key(messageId: Data([1, 2, 3, 4, 5, 6, 7, 8]), isDark: true, scale: 2)
        XCTAssertNil(snapshotter.cached(key))
        let image = await snapshotter.snapshot(key: key, place: place, size: CGSize(width: 232, height: 116), scale: 2)
        XCTAssertEqual(image?.size, CGSize(width: 232, height: 116))
        XCTAssertEqual(image?.scale, 2)
        XCTAssertEqual(snapshotter.lastRenderWasOnMainThread, false, "drawing must happen off the main thread")
        XCTAssertNotNil(snapshotter.cached(key))
        XCTAssertNil(snapshotter.cached(MeetMapSnapshotter.Key(messageId: key.messageId, isDark: true, scale: 3)),
                     "another display scale is a different cache entry")
        let name = await snapshotter.placeName(for: place)
        XCTAssertEqual(name, "Main Stage")
    }

    /// MEET-2: tapping the card fires "Open on map" exactly once; a double tap is ignored, a later tap works.
    func testOpenOnMapTriggerFiresOncePerTap() {
        var trigger = OpenOnMapTrigger()
        let t0 = Date(timeIntervalSince1970: 1_797_100_000)
        var fired = 0
        for offset in [0.0, 0.05, 0.3] where trigger.fire(now: t0.addingTimeInterval(offset)) {
            fired += 1
        }
        XCTAssertEqual(fired, 1, "one tap (plus bounces/double tap) = one action")
        XCTAssertTrue(trigger.fire(now: t0.addingTimeInterval(OpenOnMapTrigger.minInterval + 0.01)))
        // Clock jumped back an hour: the next tap still works.
        XCTAssertTrue(trigger.fire(now: t0.addingTimeInterval(-3600)))
    }

    /// MEET-2: the card's action switches to Stages and requests the map focus once.
    @MainActor
    func testOpenOnMapActionFocusesMapOnce() throws {
        let suite = "linkup.tests.meet2.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(userDefaults: defaults, dedupStorageURL: nil, messageHistoryStorageURL: nil)
        let place = try XCTUnwrap(MeetLink.parse("x\nlinkup://meet?poi=stage-main&lat=43.965850&lon=28.643050")).place

        var trigger = OpenOnMapTrigger()
        var requests: [MapFocusRequest] = []
        let now = Date()
        for offset in [0.0, 0.1] where trigger.fire(now: now.addingTimeInterval(offset)) {
            appState.openOnMap(place)
            requests.append(try XCTUnwrap(appState.mapFocusRequest))
        }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(appState.selectedTab, .stages)
        XCTAssertEqual(appState.mapFocusRequest?.place, place)
    }
}
