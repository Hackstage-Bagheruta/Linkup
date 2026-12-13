import Foundation
import XCTest
@testable import LinkUp

/// task 850023c5 — pins `VenueBounds` (the iOS side of core `core/reports/venue_bounds.mjs`) to the ONE truth,
/// `fixtures/map/venues.json`, field by field at 1e-6, and fails on drift in either direction:
/// fixture changed but Swift pinned values stale, or bundle copy of `venues.json` diverging from the fixture.
///
/// The same numbers are asserted by `core/reports/venue_bounds.test.mjs`; the pair is the cross-platform gate.
final class VenueBoundsTests: XCTestCase {

    // MARK: - Repo Path Helpers

    private var repoRootURL: URL {
        // #filePath = <repo>/ios/LinkUpTests/VenueBoundsTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LinkUpTests
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
    }

    private var venuesFixtureURL: URL {
        repoRootURL
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent("map", isDirectory: true)
            .appendingPathComponent("venues.json")
    }

    private func loadFixtureDocument() throws -> VenueCatalogDocument {
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: venuesFixtureURL.path),
            "missing fixture \(venuesFixtureURL.path)"
        )
        return try VenueCatalogDocument.load(from: venuesFixtureURL)
    }

    // MARK: - The pinned truth (must equal core/reports/venue_bounds.test.mjs EXPECTED + fixtures/map/venues.json)

    private struct Pinned {
        let venueId: String
        let minLat: Double
        let maxLat: Double
        let minLon: Double
        let maxLon: Double
    }

    private static let pinned: [Pinned] = [
        Pinned(venueId: "nibiru", minLat: 43.945, maxLat: 43.985, minLon: 28.61, maxLon: 28.665),
        Pinned(venueId: "halo", minLat: 44.472118, maxLat: 44.481478, minLon: 26.056182, maxLon: 26.069504),
        Pinned(venueId: "beach_please", minLat: 43.960176, maxLat: 43.964269, minLon: 28.645732, maxLon: 28.650384),
    ]

    private static let tol = 1e-6

    private func assertBox(_ box: VenueBounds.Box, matches pin: Pinned, _ label: String) {
        XCTAssertEqual(box.venueId, pin.venueId, "\(label) venueId")
        XCTAssertEqual(box.minLat, pin.minLat, accuracy: Self.tol, "\(label) minLat")
        XCTAssertEqual(box.maxLat, pin.maxLat, accuracy: Self.tol, "\(label) maxLat")
        XCTAssertEqual(box.minLon, pin.minLon, accuracy: Self.tol, "\(label) minLon")
        XCTAssertEqual(box.maxLon, pin.maxLon, accuracy: Self.tol, "\(label) maxLon")
    }

    // MARK: - Fixture → boxes

    func testEveryVenueInFixtureYieldsOneBox() throws {
        let document = try loadFixtureDocument()
        let boxes = VenueBounds.boxes(from: document)
        XCTAssertEqual(boxes.count, document.venues.count, "a venue was skipped — check its selection_bbox")
        XCTAssertEqual(boxes.map(\.venueId), document.venues.map(\.id), "boxes must keep venues.json order")
    }

    func testBoxesMatchPinnedValues() throws {
        let document = try loadFixtureDocument()
        let boxes = VenueBounds.boxes(from: document)
        XCTAssertEqual(boxes.count, Self.pinned.count)
        for pin in Self.pinned {
            guard let box = VenueBounds.box(for: pin.venueId, in: boxes) else {
                XCTFail("venues.json lost venue \(pin.venueId)")
                continue
            }
            assertBox(box, matches: pin, "fixture \(pin.venueId)")
        }
    }

    func testFixtureSelectionBboxIsWestSouthEastNorth() throws {
        let document = try loadFixtureDocument()
        for venue in document.venues {
            XCTAssertEqual(venue.selectionBbox.count, 4, "\(venue.id) selection_bbox")
            let box = try XCTUnwrap(VenueBounds.box(for: venue.id, in: VenueBounds.boxes(from: document)))
            XCTAssertLessThanOrEqual(box.minLon, box.maxLon, "\(venue.id) west>east")
            XCTAssertLessThanOrEqual(box.minLat, box.maxLat, "\(venue.id) south>north")
            // The venue's own center must be selectable, otherwise "auto GPS" can never pick it.
            XCTAssertEqual(venue.center.count, 2, "\(venue.id) center")
            XCTAssertTrue(
                box.contains(lat: venue.center[1], lon: venue.center[0]),
                "\(venue.id) center \(venue.center) outside its own selection_bbox"
            )
        }
    }

    // MARK: - Bundle copy must not drift from the fixture

    func testBundledBoxesMatchFixture() throws {
        let document = try loadFixtureDocument()
        let fixtureBoxes = VenueBounds.boxes(from: document)
        let bundled = VenueBounds.bundled
        XCTAssertEqual(bundled.count, fixtureBoxes.count, "bundle venues.json differs from the fixture")
        for expected in fixtureBoxes {
            guard let actual = VenueBounds.box(for: expected.venueId, in: bundled) else {
                XCTFail("bundle venues.json is missing \(expected.venueId)")
                continue
            }
            XCTAssertEqual(actual.minLat, expected.minLat, accuracy: Self.tol, "\(expected.venueId) minLat")
            XCTAssertEqual(actual.maxLat, expected.maxLat, accuracy: Self.tol, "\(expected.venueId) maxLat")
            XCTAssertEqual(actual.minLon, expected.minLon, accuracy: Self.tol, "\(expected.venueId) minLon")
            XCTAssertEqual(actual.maxLon, expected.maxLon, accuracy: Self.tol, "\(expected.venueId) maxLon")
        }
    }

    func testDefaultBoxIsTheDefaultVenue() throws {
        let document = try loadFixtureDocument()
        let defaultBox = VenueBounds.defaultBox
        XCTAssertEqual(defaultBox.venueId, document.defaultVenueId)
        guard let pin = Self.pinned.first(where: { $0.venueId == document.defaultVenueId }) else {
            return XCTFail("no pinned box for default venue \(document.defaultVenueId)")
        }
        assertBox(defaultBox, matches: pin, "defaultBox")
    }

    // MARK: - MEET-1 / report constants stay byte-identical (now derived, not literal)

    func testMeetLinkFestivalBoundsIsTheDefaultVenueBox() {
        let box = VenueBounds.defaultBox
        XCTAssertEqual(MeetLink.festivalBounds.minLat, box.minLat, accuracy: Self.tol)
        XCTAssertEqual(MeetLink.festivalBounds.maxLat, box.maxLat, accuracy: Self.tol)
        XCTAssertEqual(MeetLink.festivalBounds.minLon, box.minLon, accuracy: Self.tol)
        XCTAssertEqual(MeetLink.festivalBounds.maxLon, box.maxLon, accuracy: Self.tol)
        // MEET-1 §1 numbers, unchanged by the switch to the single source.
        XCTAssertEqual(MeetLink.festivalBounds.minLat, 43.945, accuracy: Self.tol)
        XCTAssertEqual(MeetLink.festivalBounds.maxLat, 43.985, accuracy: Self.tol)
        XCTAssertEqual(MeetLink.festivalBounds.minLon, 28.61, accuracy: Self.tol)
        XCTAssertEqual(MeetLink.festivalBounds.maxLon, 28.665, accuracy: Self.tol)
    }

    func testReportRulesBoundsStayMEET1Compatible() {
        XCTAssertEqual(IssueReportRules.bounds, MeetLink.festivalBounds)
        XCTAssertEqual(IssueReportRules.venueBounds.count, Self.pinned.count)
    }

    // MARK: - Admission: Nibiru OR Sala Halo, never the street between them

    func testInBoundsAcceptsBothVenues() {
        // Nibiru center 43.964269/28.642998, Sala Halo center 44.476798/26.062843 (E6 on the wire grid).
        XCTAssertTrue(IssueReportRules.inBounds(latE6: 43_964_269, lonE6: 28_642_998))
        XCTAssertTrue(IssueReportRules.inBounds(latE6: 44_476_798, lonE6: 26_062_843))
        // Corners are inclusive (same as core `inAnyVenueBounds`).
        XCTAssertTrue(IssueReportRules.inBounds(latE6: 43_945_000, lonE6: 28_610_000))
        XCTAssertTrue(IssueReportRules.inBounds(latE6: 44_481_478, lonE6: 26_069_504))
    }

    func testInBoundsRejectsOutside() {
        // Bucharest city centre (44.4268/26.1025) is south-east of Sala Halo → must be rejected.
        XCTAssertFalse(IssueReportRules.inBounds(latE6: 44_426_800, lonE6: 26_102_500))
        // One microdegree past each venue's edges.
        XCTAssertFalse(IssueReportRules.inBounds(latE6: 43_944_999, lonE6: 28_642_998))
        XCTAssertFalse(IssueReportRules.inBounds(latE6: 43_985_001, lonE6: 28_642_998))
        XCTAssertFalse(IssueReportRules.inBounds(latE6: 43_964_269, lonE6: 28_609_999))
        XCTAssertFalse(IssueReportRules.inBounds(latE6: 43_964_269, lonE6: 28_665_001))
        XCTAssertFalse(IssueReportRules.inBounds(latE6: 44_472_117, lonE6: 26_062_843))
        XCTAssertFalse(IssueReportRules.inBounds(latE6: 44_481_479, lonE6: 26_062_843))
        // Nothing (0, 0) — a fix that never arrived must not pass admission.
        XCTAssertFalse(IssueReportRules.inBounds(latE6: 0, lonE6: 0))
    }

    func testVenueIdsInside() {
        XCTAssertEqual(VenueBounds.venueIdsInside(latE6: 43_964_269, lonE6: 28_642_998), ["nibiru"])
        XCTAssertEqual(VenueBounds.venueIdsInside(latE6: 44_475_200, lonE6: 26_069_000), ["halo"])
        XCTAssertEqual(VenueBounds.venueIdsInside(latE6: 44_426_800, lonE6: 26_102_500), [])
    }

    // MARK: - Degree / microdegree parity with the report rules

    func testToMicroE6MatchesIssueReportRulesToMicro() throws {
        let samples: [Double] = [0, 1e-7, 0.0000005, 12.3456785, -0.0000005, -12.3456785, 28.642998, 43.945, -26.069]
        for sample in samples {
            let expected = try XCTUnwrap(IssueReportRules.toMicro(sample), "toMicro \(sample)")
            XCTAssertEqual(VenueBounds.toMicroE6(sample), expected, "toMicro \(sample)")
        }
        for pin in Self.pinned {
            let minLat = try XCTUnwrap(IssueReportRules.toMicro(pin.minLat))
            let maxLon = try XCTUnwrap(IssueReportRules.toMicro(pin.maxLon))
            XCTAssertEqual(VenueBounds.toMicroE6(pin.minLat), minLat)
            XCTAssertEqual(VenueBounds.toMicroE6(pin.maxLon), maxLon)
        }
    }

    func testMicroEdgeParityKeepsAdmissionIdentical() throws {
        let document = try loadFixtureDocument()
        for box in VenueBounds.boxes(from: document) {
            // The degrees and E6 forms of the same box must agree on every edge.
            XCTAssertTrue(VenueBounds.contains(lat: box.minLat, lon: box.minLon, in: [box]))
            XCTAssertTrue(VenueBounds.contains(latE6: box.minLatE6, lonE6: box.minLonE6, in: [box]))
            XCTAssertFalse(VenueBounds.contains(lat: box.minLat - 1e-5, lon: box.minLon, in: [box]))
        }
    }

    // MARK: - Fail loudly instead of widening the festival

    func testMalformedSelectionBboxIsSkippedNotWidened() {
        func venue(_ id: String, _ sel: [Double]) -> VenueEntry {
            VenueEntry(
                id: id,
                name: id,
                displayName: id,
                geojson: "\(id).geojson",
                center: [0, 0],
                defaultZoom: 16,
                bearingDeg: 0,
                bbox: sel,
                selectionBbox: sel,
                stages: [],
                hasHeatmap: false,
                heatZones: nil,
                isPlaceholderLocation: false
            )
        }
        let broken = VenueCatalogDocument(
            venuesVersion: 1,
            defaultVenueId: "ok",
            venues: [
                venue("ok", [26.0, 44.0, 26.1, 44.1]),
                venue("short", [26.0, 44.0, 26.1]),
                venue("inverted", [26.1, 44.1, 26.0, 44.0]),
                venue("nan", [26.0, .nan, 26.1, 44.1]),
            ]
        )
        let boxes = VenueBounds.boxes(from: broken)
        XCTAssertEqual(boxes.map(\.venueId), ["ok"], "malformed selection_bbox must be dropped, not clamped")
        XCTAssertTrue(VenueBounds.contains(lat: 44.05, lon: 26.05, in: boxes))
        XCTAssertFalse(VenueBounds.contains(lat: 44.05, lon: 26.15, in: boxes))
    }

    func testEmptyCatalogFailsClosed() {
        let empty = VenueCatalogDocument(venuesVersion: 1, defaultVenueId: "nibiru", venues: [])
        XCTAssertTrue(VenueBounds.boxes(from: empty).isEmpty)
        XCTAssertFalse(VenueBounds.contains(lat: 43.964269, lon: 28.642998, in: []), "no venue ⇒ no admission")
    }

    // MARK: - REPORT-3VENUES: replay core/reports/traces/report_vectors.json bounds[]

    private struct ReportBoundsVectorFile: Decodable {
        struct Entry: Decodable {
            struct Expected: Decodable {
                let in_bounds: Bool
                let venue_id: String?
            }
            let id: String
            let lat: Double
            let lon: Double
            let lat_e6: Int32
            let lon_e6: Int32
            let expected: Expected
        }
        let bounds: [Entry]
    }

    func testReplayReportVectorsBounds() throws {
        let vectorsURL = repoRootURL
            .appendingPathComponent("core", isDirectory: true)
            .appendingPathComponent("reports", isDirectory: true)
            .appendingPathComponent("traces", isDirectory: true)
            .appendingPathComponent("report_vectors.json")
        let data = try Data(contentsOf: vectorsURL)
        let parsed = try JSONDecoder().decode(ReportBoundsVectorFile.self, from: data)
        XCTAssertGreaterThanOrEqual(parsed.bounds.count, 4, "expected all 4 REPORT-3VENUES bounds vectors")

        let boxes = VenueBounds.boxes(from: try loadFixtureDocument())
        for entry in parsed.bounds {
            XCTAssertEqual(
                IssueReportRules.inBounds(latE6: entry.lat_e6, lonE6: entry.lon_e6),
                entry.expected.in_bounds,
                "\(entry.id): IssueReportRules.inBounds(latE6:lonE6:)"
            )
            XCTAssertEqual(
                VenueBounds.contains(lat: entry.lat, lon: entry.lon, in: boxes),
                entry.expected.in_bounds,
                "\(entry.id): VenueBounds.contains(lat:lon:)"
            )
            XCTAssertEqual(
                VenueBounds.resolveVenueId(lat: entry.lat, lon: entry.lon, in: boxes),
                entry.expected.venue_id,
                "\(entry.id): VenueBounds.resolveVenueId(lat:lon:)"
            )
            XCTAssertEqual(
                VenueBounds.resolveVenueId(latE6: entry.lat_e6, lonE6: entry.lon_e6, in: boxes),
                entry.expected.venue_id,
                "\(entry.id): VenueBounds.resolveVenueId(latE6:lonE6:)"
            )
        }
    }
}
