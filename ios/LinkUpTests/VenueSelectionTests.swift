import Foundation
import XCTest
@testable import LinkUp

/// VENUE-HALO (923ef7dc): replays `core/map/traces/venue_selection_vectors.json`,
/// validates both `nibiru.geojson` and `halo.geojson`, and verifies `AppState`
/// GPS auto-selection + manual venue override/reset.
final class VenueSelectionTests: XCTestCase {

    // MARK: - Repo Path Helpers

    private var repoRootURL: URL {
        // #filePath = <repo>/ios/LinkUpTests/VenueSelectionTests.swift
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

    private var nibiruGeoJSONURL: URL {
        repoRootURL
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent("map", isDirectory: true)
            .appendingPathComponent("nibiru.geojson")
    }

    private var haloGeoJSONURL: URL {
        repoRootURL
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent("map", isDirectory: true)
            .appendingPathComponent("halo.geojson")
    }

    private var vectorsURL: URL {
        repoRootURL
            .appendingPathComponent("core", isDirectory: true)
            .appendingPathComponent("map", isDirectory: true)
            .appendingPathComponent("traces", isDirectory: true)
            .appendingPathComponent("venue_selection_vectors.json")
    }

    // MARK: - Vector Schema

    private struct VectorGPSFix: Decodable {
        let lat: Double
        let lon: Double
    }

    private struct VectorInput: Decodable {
        let gpsFix: VectorGPSFix?
        let manualVenueId: String?
    }

    private struct VectorExpected: Decodable {
        let venueId: String
        let mode: VenueSelectionMode
        let hasHeatmap: Bool
        let stages: [String]
    }

    private struct VectorCase: Decodable {
        let name: String
        let input: VectorInput
        let expected: VectorExpected
    }

    private struct VectorFile: Decodable {
        let venues_v: Int
        let cases: [VectorCase]
    }

    // MARK: - 1. Parity Replay of core/map/traces/venue_selection_vectors.json

    func testReplayVenueSelectionVectors() throws {
        let catalog = try VenueCatalogDocument.load(from: venuesFixtureURL)
        XCTAssertEqual(catalog.venuesVersion, 1)
        XCTAssertEqual(catalog.defaultVenueId, "nibiru")
        XCTAssertGreaterThanOrEqual(catalog.venues.count, 3)
        XCTAssertTrue(Set(["nibiru", "halo", "beach_please"]).isSubset(of: Set(catalog.venues.map(\.id))))

        let vectorsData = try Data(contentsOf: vectorsURL)
        let vectors = try JSONDecoder().decode(VectorFile.self, from: vectorsData)
        XCTAssertEqual(vectors.venues_v, 1)
        XCTAssertEqual(vectors.cases.count, 8, "Expected all 8 VENUE-HALO selection vectors")

        for testCase in vectors.cases {
            let fix: (lat: Double, lon: Double)? = testCase.input.gpsFix.map { ($0.lat, $0.lon) }
            let result = VenueSelector.selectVenue(
                catalog,
                gpsFix: fix,
                manualVenueId: testCase.input.manualVenueId
            )

            XCTAssertEqual(result.venueId, testCase.expected.venueId, "\(testCase.name): venueId")
            XCTAssertEqual(result.mode, testCase.expected.mode, "\(testCase.name): mode")
            XCTAssertEqual(result.hasHeatmap, testCase.expected.hasHeatmap, "\(testCase.name): hasHeatmap")
            XCTAssertEqual(result.stages, testCase.expected.stages, "\(testCase.name): stages")
        }
    }

    // MARK: - 2. Parse & Validate Both Nibiru and Sala Halo GeoJSON

    func testParseAndValidateNibiruAndHaloGeoJSON() throws {
        let catalog = try VenueCatalogDocument.load(from: venuesFixtureURL)
        let nibiruEntry = try XCTUnwrap(catalog.venues.first { $0.id == "nibiru" })
        let haloEntry = try XCTUnwrap(catalog.venues.first { $0.id == "halo" })

        let nibiruDoc = try FestivalMapDocument.decode(from: Data(contentsOf: nibiruGeoJSONURL))
        try nibiruDoc.validate(againstStageNames: Set(nibiruEntry.stages))
        XCTAssertEqual(nibiruDoc.metadata.mapV, 1)
        XCTAssertFalse(nibiruDoc.features.isEmpty)

        let haloDoc = try FestivalMapDocument.decode(from: Data(contentsOf: haloGeoJSONURL))
        try haloDoc.validate(againstStageNames: Set(haloEntry.stages))
        XCTAssertEqual(haloDoc.metadata.mapV, 1)
        XCTAssertEqual(haloDoc.metadata.venue, "Sala Halo")
        XCTAssertFalse(haloDoc.features.isEmpty)

        let haloKinds = Set(haloDoc.features.map(\.properties.kind))
        let requiredHaloPOIKinds: [FestivalFeatureKind] = [.stage, .bar, .entrance, .wc, .info, .exit]
        for kind in requiredHaloPOIKinds {
            XCTAssertTrue(
                haloKinds.contains(kind),
                "Sala Halo GeoJSON should include at least one '\(kind.rawValue)' POI"
            )
        }
    }

    // MARK: - 3. AppState GPS Auto-Select & Manual Override / Reset

    @MainActor
    func testAppStateVenueSelectionGPSAndManualOverride() throws {
        let suite = "linkup.tests.venue.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let catalog = try VenueCatalogDocument.load(from: venuesFixtureURL)
        let appState = AppState(userDefaults: defaults, venueCatalog: catalog)

        // Default before any GPS fix or manual selection is Nibiru with heatmap enabled.
        XCTAssertEqual(appState.activeVenue.id, "nibiru")
        XCTAssertEqual(appState.activeVenueSelection.mode, .default)
        XCTAssertTrue(appState.activeVenueHasHeatmap)
        XCTAssertEqual(appState.activeVenueStages, ["Garden Stage", "Main Stage"])

        // GPS fix at Sala Halo (Bd. Expoziției, Bucharest) auto-selects Halo with heatmap hidden.
        appState.updateVenueSelectionForGPS(lat: 44.4752, lon: 26.069)
        XCTAssertEqual(appState.activeVenue.id, "halo")
        XCTAssertEqual(appState.activeVenueSelection.mode, .autoGPS)
        XCTAssertFalse(appState.activeVenueHasHeatmap)
        XCTAssertEqual(appState.activeVenueStages, ["Main Stage"])

        // GPS fix at Nibiru (Costinești) auto-selects Nibiru with heatmap enabled.
        appState.updateVenueSelectionForGPS(lat: 43.964269, lon: 28.642998)
        XCTAssertEqual(appState.activeVenue.id, "nibiru")
        XCTAssertEqual(appState.activeVenueSelection.mode, .autoGPS)
        XCTAssertTrue(appState.activeVenueHasHeatmap)
        XCTAssertEqual(appState.activeVenueStages, ["Garden Stage", "Main Stage"])

        // Manual override to Sala Halo wins over Nibiru GPS fix.
        appState.selectManualVenue("halo")
        XCTAssertEqual(appState.manualVenueId, "halo")
        XCTAssertEqual(appState.activeVenue.id, "halo")
        XCTAssertEqual(appState.activeVenueSelection.mode, .manual)
        XCTAssertFalse(appState.activeVenueHasHeatmap)

        // Subsequent GPS updates keep the manual override active.
        appState.updateVenueSelectionForGPS(lat: 43.964269, lon: 28.642998)
        XCTAssertEqual(appState.activeVenue.id, "halo")
        XCTAssertEqual(appState.activeVenueSelection.mode, .manual)

        // Clearing manual selection returns to Auto (GPS) using the latest GPS fix (Nibiru).
        appState.selectManualVenue(nil)
        XCTAssertNil(appState.manualVenueId)
        XCTAssertEqual(appState.activeVenue.id, "nibiru")
        XCTAssertEqual(appState.activeVenueSelection.mode, .autoGPS)
        XCTAssertTrue(appState.activeVenueHasHeatmap)
    }

    // MARK: - 4. REPORT-3VENUES Tightest selection_bbox Attribution

    func testTightestSelectionBboxPicksBeachPleaseAndMatchesReportAttribution() throws {
        let catalog = try VenueCatalogDocument.load(from: venuesFixtureURL)
        let reversedCatalog = VenueCatalogDocument(
            venuesVersion: catalog.venuesVersion,
            defaultVenueId: catalog.defaultVenueId,
            venues: Array(catalog.venues.reversed())
        )

        // Beach, Please! center & NW corner are nested inside Nibiru's wider Costinești selection_bbox.
        let beachSamples: [(label: String, lat: Double, lon: Double)] = [
            ("beach_center", 43.961921, 28.647915),
            ("beach_nw_corner", 43.964259, 28.645742),
        ]

        for sample in beachSamples {
            let forward = VenueSelector.selectVenue(catalog, gpsFix: (sample.lat, sample.lon))
            XCTAssertEqual(forward.venueId, "beach_please", "\(sample.label) forward order")
            XCTAssertEqual(forward.mode, .autoGPS, "\(sample.label) forward mode")

            let backward = VenueSelector.selectVenue(reversedCatalog, gpsFix: (sample.lat, sample.lon))
            XCTAssertEqual(backward.venueId, "beach_please", "\(sample.label) reversed order")
            XCTAssertEqual(backward.mode, .autoGPS, "\(sample.label) reversed mode")

            let resolved = VenueBounds.resolveVenueId(
                lat: sample.lat,
                lon: sample.lon,
                in: VenueBounds.boxes(from: catalog)
            )
            XCTAssertEqual(resolved, "beach_please", "\(sample.label) VenueBounds.resolveVenueId")
        }
    }
}
