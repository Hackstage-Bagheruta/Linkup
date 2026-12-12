import Foundation
import UIKit
import XCTest
@testable import LinkUp

final class FestivalMapTests: XCTestCase {

    // MARK: - Repo Path Helpers

    private var repoRootURL: URL {
        // #filePath = <repo>/ios/LinkUpTests/FestivalMapTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LinkUpTests
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
    }

    private var mapGeoJSONURL: URL {
        let nibiru = repoRootURL
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent("map", isDirectory: true)
            .appendingPathComponent("nibiru.geojson")
        if FileManager.default.fileExists(atPath: nibiru.path) {
            return nibiru
        }
        return repoRootURL
            .appendingPathComponent("ios", isDirectory: true)
            .appendingPathComponent("LinkUp", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("sample-map-v1.geojson")
    }

    private var widgetSeedURL: URL {
        repoRootURL
            .appendingPathComponent("ios", isDirectory: true)
            .appendingPathComponent("LinkUp", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("widget-seed.json")
    }

    private func loadSeedStageNames() throws -> Set<String> {
        let data = try Data(contentsOf: widgetSeedURL)
        let seed = try JSONDecoder().decode(WidgetSeedContainer.self, from: data)
        return Set(seed.stages.map(\.stage))
    }

    // MARK: - 1. MAP-v1 GeoJSON Schema, Geometry & Stage Membership

    func testFestivalMapGeoJSONValidationAndStageNames() throws {
        let mapData = try Data(contentsOf: mapGeoJSONURL)
        let document = try FestivalMapDocument.decode(from: mapData)
        let seedStageNames = try loadSeedStageNames()

        XCTAssertEqual(document.type, "FeatureCollection")
        XCTAssertEqual(document.metadata.mapV, 1)
        XCTAssertFalse(document.metadata.attribution.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertEqual(document.metadata.center.count, 2)
        XCTAssertTrue((-180.0...180.0).contains(document.metadata.center[0]))
        XCTAssertTrue((-90.0...90.0).contains(document.metadata.center[1]))
        XCTAssertTrue(document.metadata.bearingDeg.isFinite)
        XCTAssertGreaterThan(document.metadata.defaultZoom, 0)
        XCTAssertFalse(document.features.isEmpty)

        // Full MAP-v1 validator including closed polygon rings, unique IDs, and widget-seed stage membership
        try document.validate(againstStageNames: seedStageNames)

        let stageFeatures = document.features.filter { $0.properties.kind == .stage }
        XCTAssertFalse(stageFeatures.isEmpty, "MAP-v1 document should include at least one stage feature")
        for stageFeature in stageFeatures {
            let stageName = try XCTUnwrap(stageFeature.matchedStageName)
            XCTAssertTrue(
                seedStageNames.contains(stageName),
                "Stage '\(stageName)' in map GeoJSON must match widget-seed.json"
            )
            XCTAssertNotNil(stageFeature.geometry.centroidCoordinate)
        }
    }

    // MARK: - 2. Sanitized GeoJSON for MapLibre MLNShape

    func testSanitizedFeatureCollectionStripsMetadataAndInjectsHeight() throws {
        let mapData = try Data(contentsOf: mapGeoJSONURL)
        let document = try FestivalMapDocument.decode(from: mapData)
        let sanitizedData = try document.sanitizedFeatureCollectionData()

        let jsonObj = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: sanitizedData) as? [String: Any]
        )
        XCTAssertEqual(jsonObj["type"] as? String, "FeatureCollection")
        XCTAssertNil(jsonObj["metadata"], "Top-level metadata must be stripped for strict GeoJSON parsers")

        let features = try XCTUnwrap(jsonObj["features"] as? [[String: Any]])
        XCTAssertEqual(features.count, document.features.count)

        for feature in features {
            let props = try XCTUnwrap(feature["properties"] as? [String: Any])
            XCTAssertNotNil(props["id"] as? String)
            XCTAssertNotNil(props["kind"] as? String)
            XCTAssertNotNil(props["name"] as? String)
            XCTAssertNotNil(props["height_m"] as? Double)
        }
    }

    // MARK: - 3. Shared MAP-v1 Palette Coverage (All 15 Kinds)

    func testSharedPaletteCoverageForAll15Kinds() {
        XCTAssertEqual(FestivalFeatureKind.allCases.count, 15)
        XCTAssertEqual(FestivalMapPalette.darkBackgroundHex, "#111318")
        XCTAssertEqual(FestivalMapPalette.lightBackgroundHex, "#F2F2F7")
        XCTAssertEqual(FestivalMapPalette.fillExtrusionOpacity, 0.88, accuracy: 0.0001)
        XCTAssertEqual(FestivalMapPalette.defaultPitchDegrees, 55.0, accuracy: 0.0001)

        // Spot-check shared MAP-v1 / Android MAP-4 palette hex parity
        XCTAssertEqual(FestivalFeatureKind.stage.hexColor, "#0A84FF")
        XCTAssertEqual(FestivalFeatureKind.tent.hexColor, "#5E5CE6")
        XCTAssertEqual(FestivalFeatureKind.bar.hexColor, "#FF9F0A")
        XCTAssertEqual(FestivalFeatureKind.food.hexColor, "#FF6B35")
        XCTAssertEqual(FestivalFeatureKind.wc.hexColor, "#30D158")
        XCTAssertEqual(FestivalFeatureKind.medical.hexColor, "#FF453A")
        XCTAssertEqual(FestivalFeatureKind.info.hexColor, "#64D2FF")
        XCTAssertEqual(FestivalFeatureKind.charging.hexColor, "#FFD60A")
        XCTAssertEqual(FestivalFeatureKind.water.hexColor, "#32ADE6")
        XCTAssertEqual(FestivalFeatureKind.entrance.hexColor, "#34C759")
        XCTAssertEqual(FestivalFeatureKind.exit.hexColor, "#FF3B30")
        XCTAssertEqual(FestivalFeatureKind.camping.hexColor, "#2C6E49")
        XCTAssertEqual(FestivalFeatureKind.area.hexColor, "#1E2430")
        XCTAssertEqual(FestivalFeatureKind.fence.hexColor, "#8E8E93")
        XCTAssertEqual(FestivalFeatureKind.path.hexColor, "#636366")

        let hexPattern = "^#[0-9A-Fa-f]{6}$"
        for kind in FestivalFeatureKind.allCases {
            XCTAssertNotNil(
                kind.hexColor.range(of: hexPattern, options: .regularExpression),
                "Invalid hex color for \(kind.rawValue): \(kind.hexColor)"
            )
            XCTAssertFalse(kind.sfSymbol.isEmpty)
            XCTAssertFalse(kind.displayTitle.isEmpty)
            XCTAssertGreaterThanOrEqual(kind.defaultHeightMeters, 0.0)
        }
    }

    // MARK: - 4. Negative Validation Guards

    func testValidationRejectsUnclosedPolygonAndUnknownStage() throws {
        let unclosedJSON = """
        {
          "type": "FeatureCollection",
          "metadata": {
            "map_v": 1,
            "venue": "Test",
            "center": [28.6345, 43.9385],
            "bearing_deg": 0,
            "default_zoom": 16.0,
            "attribution": "© OSM"
          },
          "features": [
            {
              "type": "Feature",
              "id": "bad-poly",
              "properties": { "kind": "bar", "name": "Open Bar", "height_m": 3 },
              "geometry": {
                "type": "Polygon",
                "coordinates": [[[28.6340, 43.9380], [28.6341, 43.9380], [28.6341, 43.9381], [28.6340, 43.9381]]]
              }
            }
          ]
        }
        """
        let unclosedDoc = try FestivalMapDocument.decode(from: Data(unclosedJSON.utf8))
        XCTAssertThrowsError(try unclosedDoc.validate()) { error in
            XCTAssertEqual(error as? FestivalMapError, .unclosedPolygonRing(featureId: "bad-poly"))
        }

        let unknownStageJSON = """
        {
          "type": "FeatureCollection",
          "metadata": {
            "map_v": 1,
            "venue": "Test",
            "center": [28.6345, 43.9385],
            "bearing_deg": 0,
            "default_zoom": 16.0,
            "attribution": "© OSM"
          },
          "features": [
            {
              "type": "Feature",
              "id": "stage-mystery",
              "properties": { "kind": "stage", "name": "Mystery Stage", "stage": "Mystery Stage", "height_m": 8 },
              "geometry": {
                "type": "Polygon",
                "coordinates": [[[28.6340, 43.9380], [28.6341, 43.9380], [28.6341, 43.9381], [28.6340, 43.9380]]]
              }
            }
          ]
        }
        """
        let unknownStageDoc = try FestivalMapDocument.decode(from: Data(unknownStageJSON.utf8))
        let seedNames = try loadSeedStageNames()
        XCTAssertThrowsError(try unknownStageDoc.validate(againstStageNames: seedNames)) { error in
            XCTAssertEqual(
                error as? FestivalMapError,
                .unknownStageName(featureId: "stage-mystery", stage: "Mystery Stage")
            )
        }
    }

    // MARK: - 5. Optional Null / Missing Feature Name Fallback (MAP-v1 name: string|null)

    func testDecodesNullAndMissingFeatureNameWithKindFallback() throws {
        let nullNameJSON = """
        {
          "type": "FeatureCollection",
          "metadata": {
            "map_v": 1,
            "venue": "NIBIRU",
            "center": [28.642998, 43.964269],
            "bearing_deg": 0,
            "default_zoom": 16.5,
            "attribution": "© OpenStreetMap contributors"
          },
          "features": [
            {
              "type": "Feature",
              "id": "osm-node-null-name",
              "properties": { "id": "osm-node-null-name", "kind": "entrance", "name": null, "height_m": 0 },
              "geometry": { "type": "Point", "coordinates": [28.64097, 43.9613] }
            },
            {
              "type": "Feature",
              "id": "wc-omitted-name",
              "properties": { "id": "wc-omitted-name", "kind": "wc" },
              "geometry": { "type": "Point", "coordinates": [28.64175, 43.96585] }
            }
          ]
        }
        """
        let doc = try FestivalMapDocument.decode(from: Data(nullNameJSON.utf8))
        try doc.validate()
        XCTAssertEqual(doc.features.count, 2)

        let nullFeat = try XCTUnwrap(doc.feature(withId: "osm-node-null-name"))
        XCTAssertNil(nullFeat.properties.name)
        XCTAssertNil(nullFeat.properties.stage)
        XCTAssertEqual(nullFeat.displayName, FestivalFeatureKind.entrance.displayTitle)
        XCTAssertFalse(nullFeat.shouldDisplayLabelAnnotation)

        let omittedFeat = try XCTUnwrap(doc.feature(withId: "wc-omitted-name"))
        XCTAssertNil(omittedFeat.properties.name)
        XCTAssertNil(omittedFeat.properties.stage)
        XCTAssertEqual(omittedFeat.displayName, FestivalFeatureKind.wc.displayTitle)
        XCTAssertFalse(omittedFeat.shouldDisplayLabelAnnotation)

        let sanitized = try doc.sanitizedFeatureCollectionData()
        let jsonObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: sanitized) as? [String: Any])
        let feats = try XCTUnwrap(jsonObj["features"] as? [[String: Any]])
        XCTAssertEqual(feats.count, 2)
        for f in feats {
            let props = try XCTUnwrap(f["properties"] as? [String: Any])
            XCTAssertFalse((props["name"] as? String ?? "").isEmpty)
        }
    }

    // MARK: - 6. SAT-2b Offline Satellite Asset, Zero HTTP, Attribution & Mode Toggle

    func testBundledSatelliteAssetExistsDecodesAndHasZeroHTTPURLs() throws {
        // 1. Verify bundled asset inside LinkUp app bundle (copied by postBuildScripts)
        let asset = try XCTUnwrap(
            FestivalSatelliteAsset.loadBundled(bundle: .main),
            "nibiru_sentinel2.json and nibiru_sentinel2.jpg must be bundled in LinkUp.app"
        )
        XCTAssertTrue(asset.imageURL.isFileURL)
        XCTAssertEqual(asset.overlay.satV, 1)
        XCTAssertTrue(
            asset.overlay.attribution.contains("Contains modified Copernicus Sentinel data"),
            "Satellite attribution must credit Copernicus Sentinel"
        )

        let image = try XCTUnwrap(UIImage(contentsOfFile: asset.imageURL.path))
        XCTAssertEqual(Int(image.size.width * image.scale), asset.overlay.width)
        XCTAssertEqual(Int(image.size.height * image.scale), asset.overlay.height)

        let corners = try XCTUnwrap(asset.overlay.corners)
        XCTAssertEqual(asset.overlay.bbox.count, 4)
        let west = asset.overlay.bbox[0]
        let south = asset.overlay.bbox[1]
        let east = asset.overlay.bbox[2]
        let north = asset.overlay.bbox[3]
        XCTAssertEqual(corners.topLeft.longitude, west, accuracy: 1e-6)
        XCTAssertEqual(corners.topLeft.latitude, north, accuracy: 1e-6)
        XCTAssertEqual(corners.topRight.longitude, east, accuracy: 1e-6)
        XCTAssertEqual(corners.topRight.latitude, north, accuracy: 1e-6)
        XCTAssertEqual(corners.bottomRight.longitude, east, accuracy: 1e-6)
        XCTAssertEqual(corners.bottomRight.latitude, south, accuracy: 1e-6)
        XCTAssertEqual(corners.bottomLeft.longitude, west, accuracy: 1e-6)
        XCTAssertEqual(corners.bottomLeft.latitude, south, accuracy: 1e-6)

        // 2. Zero http:// or https:// URLs in bundled satellite JSON AND offline MapLibre style JSON
        let metaURL = try XCTUnwrap(Bundle.main.url(forResource: "nibiru_sentinel2", withExtension: "json"))
        let metaText = try String(contentsOf: metaURL, encoding: .utf8)
        XCTAssertFalse(metaText.contains("http://"), "Offline satellite metadata must not reference http://")
        XCTAssertFalse(metaText.contains("https://"), "Offline satellite metadata must not reference https://")

        for dark in [false, true] {
            let styleJSON = FestivalMapOfflineStyle.styleJSONString(isDarkMode: dark)
            XCTAssertFalse(styleJSON.contains("http://"), "Offline MapLibre style must not reference http://")
            XCTAssertFalse(styleJSON.contains("https://"), "Offline MapLibre style must not reference https://")
        }
    }

    func testSatelliteModeDefaultsAttributionAndSemiTransparentExtrusions() {
        XCTAssertEqual(FestivalMapMode.defaultMode, .satellite)

        let satAttr = FestivalSatelliteOverlay.attributionText(
            mapAttribution: "© OpenStreetMap contributors",
            satelliteAttribution: "Contains modified Copernicus Sentinel data 2026",
            mode: .satellite
        )
        XCTAssertTrue(satAttr.contains("Contains modified Copernicus Sentinel data 2026"))
        XCTAssertTrue(satAttr.contains("© OpenStreetMap contributors"))

        let mapAttr = FestivalSatelliteOverlay.attributionText(
            mapAttribution: "© OpenStreetMap contributors",
            satelliteAttribution: "Contains modified Copernicus Sentinel data 2026",
            mode: .map
        )
        XCTAssertEqual(mapAttr, "© OpenStreetMap contributors")

        // Extrusions are semi-transparent in Satellite mode so ground shows through, opaque-ish in Map mode
        XCTAssertLessThan(
            FestivalMapPalette.extrusionOpacity(for: .stage, mode: .satellite),
            FestivalMapPalette.extrusionOpacity(for: .stage, mode: .map)
        )
        XCTAssertLessThan(
            FestivalMapPalette.extrusionOpacity(for: .area, mode: .satellite),
            FestivalMapPalette.extrusionOpacity(for: .stage, mode: .satellite)
        )
        XCTAssertEqual(FestivalMapPalette.extrusionOpacity(for: .stage, mode: .map), 0.88, accuracy: 0.0001)
    }
}
