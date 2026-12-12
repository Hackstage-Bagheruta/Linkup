import CoreLocation
import Foundation

// MARK: - Shared MAP-v1 Palette & Constants (Android MAP-4 Parity)

public enum FestivalMapMode: String, CaseIterable, Equatable, Sendable {
    case satellite
    case map

    public static let defaultMode: FestivalMapMode = .satellite

    public var displayTitle: String {
        switch self {
        case .satellite: return "Satellite"
        case .map: return "Map"
        }
    }
}

public enum FestivalMapPalette {
    public static let darkBackgroundHex = "#111318"
    public static let lightBackgroundHex = "#F2F2F7"
    public static let fillExtrusionOpacity: Double = 0.88
    /// Semi-transparent 3D buildings/stages in Satellite mode so ground imagery shows through.
    public static let satelliteFillExtrusionOpacity: Double = 0.72
    /// Lightly tinted venue perimeter ground in Satellite mode so Sentinel-2 terrain stays legible.
    public static let satelliteAreaExtrusionOpacity: Double = 0.18
    public static let defaultPitchDegrees: Double = 55.0
    public static let flatPitchDegrees: Double = 0.0

    public static func extrusionOpacity(for kind: FestivalFeatureKind, mode: FestivalMapMode) -> Double {
        switch mode {
        case .map:
            return fillExtrusionOpacity
        case .satellite:
            return kind == .area ? satelliteAreaExtrusionOpacity : satelliteFillExtrusionOpacity
        }
    }
}

public enum FestivalFeatureKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case stage
    case tent
    case bar
    case food
    case wc
    case medical
    case info
    case charging
    case water
    case entrance
    case exit
    case camping
    case area
    case fence
    case path

    /// Shared MAP-v1 hex color (identical to Android MAP-4).
    public var hexColor: String {
        switch self {
        case .stage: return "#0A84FF"
        case .tent: return "#5E5CE6"
        case .bar: return "#FF9F0A"
        case .food: return "#FF6B35"
        case .wc: return "#30D158"
        case .medical: return "#FF453A"
        case .info: return "#64D2FF"
        case .charging: return "#FFD60A"
        case .water: return "#32ADE6"
        case .entrance: return "#34C759"
        case .exit: return "#FF3B30"
        case .camping: return "#2C6E49"
        case .area: return "#1E2430"
        case .fence: return "#8E8E93"
        case .path: return "#636366"
        }
    }

    /// Default 3D extrusion height in meters when `height_m` is omitted.
    public var defaultHeightMeters: Double {
        switch self {
        case .stage: return 8.0
        case .tent: return 4.0
        case .bar: return 3.0
        case .food: return 3.0
        case .wc, .medical, .info, .charging, .water, .entrance, .exit: return 2.5
        case .camping: return 0.5
        case .area: return 0.2
        case .fence, .path: return 0.0
        }
    }

    /// SF Symbol used for native offline map badges & POI sheets.
    public var sfSymbol: String {
        switch self {
        case .stage: return "music.mic"
        case .tent: return "tent.fill"
        case .bar: return "wineglass.fill"
        case .food: return "fork.knife"
        case .wc: return "figure.stand"
        case .medical: return "cross.case.fill"
        case .info: return "info.circle.fill"
        case .charging: return "bolt.fill"
        case .water: return "drop.fill"
        case .entrance: return "arrow.right.to.line.circle.fill"
        case .exit: return "arrow.left.to.line.circle.fill"
        case .camping: return "tent.2.fill"
        case .area: return "map.fill"
        case .fence: return "line.diagonal"
        case .path: return "figure.walk"
        }
    }

    public var displayTitle: String {
        switch self {
        case .stage: return "Stage"
        case .tent: return "Tent"
        case .bar: return "Bar"
        case .food: return "Food"
        case .wc: return "Restroom (WC)"
        case .medical: return "Medical"
        case .info: return "Info"
        case .charging: return "Charging"
        case .water: return "Water"
        case .entrance: return "Entrance"
        case .exit: return "Exit"
        case .camping: return "Camping"
        case .area: return "Venue Area"
        case .fence: return "Perimeter"
        case .path: return "Walkway"
        }
    }

    public static var polygonExtrusionKinds: [FestivalFeatureKind] {
        [
            .area, .camping, .stage, .tent, .bar, .food,
            .wc, .medical, .info, .charging, .water, .entrance, .exit
        ]
    }

    public static var pointCircleKinds: [FestivalFeatureKind] {
        [.wc, .medical, .info, .entrance, .exit, .charging, .water]
    }
}

// MARK: - GeoJSON MAP-v1 Models

public struct FestivalMapMetadata: Codable, Equatable, Sendable {
    public let mapV: Int
    public let venue: String
    public let center: [Double]
    public let bearingDeg: Double
    public let defaultZoom: Double
    public let attribution: String
    public let generatedFrom: String?

    public enum CodingKeys: String, CodingKey {
        case mapV = "map_v"
        case venue
        case center
        case bearingDeg = "bearing_deg"
        case defaultZoom = "default_zoom"
        case attribution
        case generatedFrom = "generated_from"
    }

    public var centerCoordinate: CLLocationCoordinate2D {
        guard center.count >= 2 else {
            return CLLocationCoordinate2D(latitude: 43.9385, longitude: 28.6345)
        }
        return CLLocationCoordinate2D(latitude: center[1], longitude: center[0])
    }
}

public struct FestivalMapProperties: Codable, Equatable, Sendable {
    public let kind: FestivalFeatureKind
    public let name: String?
    public let stage: String?
    public let heightM: Double?

    public enum CodingKeys: String, CodingKey {
        case kind
        case name
        case stage
        case heightM = "height_m"
    }
}

public enum FestivalMapGeometry: Codable, Equatable, Sendable {
    case point([Double])
    case lineString([[Double]])
    case polygon([[[Double]]])

    private enum CodingKeys: String, CodingKey {
        case type
        case coordinates
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "Point":
            let coords = try container.decode([Double].self, forKey: .coordinates)
            self = .point(coords)
        case "LineString":
            let coords = try container.decode([[Double]].self, forKey: .coordinates)
            self = .lineString(coords)
        case "Polygon":
            let coords = try container.decode([[[Double]]].self, forKey: .coordinates)
            self = .polygon(coords)
        default:
            throw FestivalMapError.unsupportedGeometryType(type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .point(let coords):
            try container.encode("Point", forKey: .type)
            try container.encode(coords, forKey: .coordinates)
        case .lineString(let coords):
            try container.encode("LineString", forKey: .type)
            try container.encode(coords, forKey: .coordinates)
        case .polygon(let coords):
            try container.encode("Polygon", forKey: .type)
            try container.encode(coords, forKey: .coordinates)
        }
    }

    public var hasValidCoordinates: Bool {
        switch self {
        case .point(let pos):
            return Self.isValidPosition(pos)
        case .lineString(let line):
            return line.count >= 2 && line.allSatisfy(Self.isValidPosition)
        case .polygon(let rings):
            return !rings.isEmpty && rings.allSatisfy { ring in
                ring.count >= 4 && ring.allSatisfy(Self.isValidPosition)
            }
        }
    }

    public var hasClosedPolygonRings: Bool {
        guard case .polygon(let rings) = self else { return true }
        guard !rings.isEmpty else { return false }
        for ring in rings {
            guard ring.count >= 4,
                  let first = ring.first,
                  let last = ring.last,
                  first.count >= 2,
                  last.count >= 2,
                  abs(first[0] - last[0]) < 1e-9,
                  abs(first[1] - last[1]) < 1e-9 else {
                return false
            }
        }
        return true
    }

    public var centroidCoordinate: CLLocationCoordinate2D? {
        switch self {
        case .point(let pos):
            guard pos.count >= 2 else { return nil }
            return CLLocationCoordinate2D(latitude: pos[1], longitude: pos[0])

        case .lineString(let line):
            guard !line.isEmpty else { return nil }
            let mid = line[line.count / 2]
            guard mid.count >= 2 else { return nil }
            return CLLocationCoordinate2D(latitude: mid[1], longitude: mid[0])

        case .polygon(let rings):
            guard let outer = rings.first, outer.count >= 4 else { return nil }
            // Exclude closing duplicate vertex when averaging centroid.
            let vertices = outer.dropLast()
            guard !vertices.isEmpty else { return nil }
            var sumLon = 0.0
            var sumLat = 0.0
            for v in vertices where v.count >= 2 {
                sumLon += v[0]
                sumLat += v[1]
            }
            let count = Double(vertices.count)
            return CLLocationCoordinate2D(latitude: sumLat / count, longitude: sumLon / count)
        }
    }

    private static func isValidPosition(_ pos: [Double]) -> Bool {
        guard pos.count >= 2 else { return false }
        let lon = pos[0]
        let lat = pos[1]
        return lon.isFinite && lat.isFinite && (-180.0...180.0).contains(lon) && (-90.0...90.0).contains(lat)
    }
}

public struct FestivalMapFeature: Identifiable, Codable, Equatable, Sendable {
    public let type: String
    public let id: String
    public let properties: FestivalMapProperties
    public let geometry: FestivalMapGeometry

    public var resolvedHeightMeters: Double {
        max(0.0, properties.heightM ?? properties.kind.defaultHeightMeters)
    }

    public var displayName: String {
        if let n = properties.name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
            return n
        }
        return properties.kind.displayTitle
    }

    public var matchedStageName: String? {
        guard properties.kind == .stage else { return nil }
        if let explicit = properties.stage, !explicit.isEmpty {
            return explicit
        }
        if let n = properties.name, !n.isEmpty {
            return n
        }
        return nil
    }

    public var shouldDisplayLabelAnnotation: Bool {
        switch properties.kind {
        case .path, .fence, .area:
            return false
        default:
            guard let n = properties.name?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return false
            }
            return !n.isEmpty
        }
    }
}

public enum FestivalMapError: LocalizedError, Equatable, Sendable {
    case bundledResourceMissing
    case unsupportedGeometryType(String)
    case invalidCollectionType(String)
    case unsupportedMapVersion(Int)
    case missingAttribution
    case invalidMetadataCenter
    case invalidZoomOrBearing
    case emptyFeatures
    case duplicateFeatureId(String)
    case emptyFeatureId
    case invalidCoordinates(featureId: String)
    case unclosedPolygonRing(featureId: String)
    case unknownStageName(featureId: String, stage: String)

    public var errorDescription: String? {
        switch self {
        case .bundledResourceMissing:
            return "Bundled festival map GeoJSON (nibiru.geojson or sample-map-v1.geojson) not found."
        case .unsupportedGeometryType(let type):
            return "Unsupported GeoJSON geometry type '\(type)'."
        case .invalidCollectionType(let type):
            return "Expected GeoJSON FeatureCollection, got '\(type)'."
        case .unsupportedMapVersion(let v):
            return "Unsupported MAP-v1 version map_v=\(v). Expected 1."
        case .missingAttribution:
            return "Festival map metadata.attribution must not be empty."
        case .invalidMetadataCenter:
            return "Festival map metadata.center must be a valid [lon, lat] WGS84 coordinate."
        case .invalidZoomOrBearing:
            return "Festival map metadata default_zoom and bearing_deg must be valid finite numbers."
        case .emptyFeatures:
            return "Festival map must contain at least one feature."
        case .duplicateFeatureId(let id):
            return "Duplicate festival map feature id '\(id)'."
        case .emptyFeatureId:
            return "Festival map feature id must not be empty."
        case .invalidCoordinates(let id):
            return "Feature '\(id)' contains invalid WGS84 coordinates."
        case .unclosedPolygonRing(let id):
            return "Polygon feature '\(id)' has an unclosed ring."
        case .unknownStageName(let id, let stage):
            return "Stage feature '\(id)' references stage '\(stage)' not present in widget-seed.json."
        }
    }
}

public struct FestivalMapDocument: Codable, Equatable, Sendable {
    public let type: String
    public let metadata: FestivalMapMetadata
    public let features: [FestivalMapFeature]

    public static func decode(from data: Data) throws -> FestivalMapDocument {
        try JSONDecoder().decode(FestivalMapDocument.self, from: data)
    }

    /// Loads `nibiru.geojson` from the app bundle when present, falling back to `sample-map-v1.geojson`.
    public static func loadBundled(bundle: Bundle = .main) throws -> FestivalMapDocument {
        let url = bundle.url(forResource: "nibiru", withExtension: "geojson")
            ?? bundle.url(forResource: "sample-map-v1", withExtension: "geojson")
        guard let url else {
            throw FestivalMapError.bundledResourceMissing
        }
        let data = try Data(contentsOf: url)
        return try decode(from: data)
    }

    /// Validates all MAP-v1 structural, geometric, attribution, and stage-name invariants.
    public func validate(againstStageNames validStageNames: Set<String>? = nil) throws {
        guard type == "FeatureCollection" else {
            throw FestivalMapError.invalidCollectionType(type)
        }
        guard metadata.mapV == 1 else {
            throw FestivalMapError.unsupportedMapVersion(metadata.mapV)
        }
        guard !metadata.attribution.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw FestivalMapError.missingAttribution
        }
        guard metadata.center.count == 2,
              metadata.center[0].isFinite,
              metadata.center[1].isFinite,
              (-180.0...180.0).contains(metadata.center[0]),
              (-90.0...90.0).contains(metadata.center[1]) else {
            throw FestivalMapError.invalidMetadataCenter
        }
        guard metadata.defaultZoom.isFinite,
              metadata.defaultZoom > 0,
              metadata.bearingDeg.isFinite else {
            throw FestivalMapError.invalidZoomOrBearing
        }
        guard !features.isEmpty else {
            throw FestivalMapError.emptyFeatures
        }

        var seenIds = Set<String>()
        for feature in features {
            guard !feature.id.isEmpty else {
                throw FestivalMapError.emptyFeatureId
            }
            guard seenIds.insert(feature.id).inserted else {
                throw FestivalMapError.duplicateFeatureId(feature.id)
            }
            guard feature.geometry.hasValidCoordinates else {
                throw FestivalMapError.invalidCoordinates(featureId: feature.id)
            }
            guard feature.geometry.hasClosedPolygonRings else {
                throw FestivalMapError.unclosedPolygonRing(featureId: feature.id)
            }
            if feature.properties.kind == .stage, let validStageNames {
                let stageName = feature.matchedStageName ?? ""
                guard validStageNames.contains(stageName) else {
                    throw FestivalMapError.unknownStageName(featureId: feature.id, stage: stageName)
                }
            }
        }
    }

    /// Returns a clean RFC 7946 FeatureCollection JSON payload (top-level `metadata` stripped,
    /// `id` and resolved `height_m` guaranteed in each feature's `properties`) for `MLNShape(data:encoding:)`.
    public func sanitizedFeatureCollectionData() throws -> Data {
        struct SanitizedProperties: Encodable {
            let id: String
            let kind: String
            let name: String
            let stage: String?
            let height_m: Double
        }

        struct SanitizedFeature: Encodable {
            let type: String
            let id: String
            let properties: SanitizedProperties
            let geometry: FestivalMapGeometry
        }

        struct SanitizedCollection: Encodable {
            let type: String
            let features: [SanitizedFeature]
        }

        let sanitizedFeatures = features.map { feature in
            SanitizedFeature(
                type: "Feature",
                id: feature.id,
                properties: SanitizedProperties(
                    id: feature.id,
                    kind: feature.properties.kind.rawValue,
                    name: feature.displayName,
                    stage: feature.properties.stage,
                    height_m: feature.resolvedHeightMeters
                ),
                geometry: feature.geometry
            )
        }

        let collection = SanitizedCollection(type: "FeatureCollection", features: sanitizedFeatures)
        return try JSONEncoder().encode(collection)
    }

    public func feature(withId id: String) -> FestivalMapFeature? {
        features.first { $0.id == id }
    }
}

// MARK: - SAT-2a / SAT-2b Offline Satellite Overlay Contract

public struct FestivalSatelliteCorners: Equatable, Sendable {
    public let topLeft: CLLocationCoordinate2D
    public let topRight: CLLocationCoordinate2D
    public let bottomRight: CLLocationCoordinate2D
    public let bottomLeft: CLLocationCoordinate2D

    public static func == (lhs: FestivalSatelliteCorners, rhs: FestivalSatelliteCorners) -> Bool {
        lhs.topLeft.latitude == rhs.topLeft.latitude &&
            lhs.topLeft.longitude == rhs.topLeft.longitude &&
            lhs.topRight.latitude == rhs.topRight.latitude &&
            lhs.topRight.longitude == rhs.topRight.longitude &&
            lhs.bottomRight.latitude == rhs.bottomRight.latitude &&
            lhs.bottomRight.longitude == rhs.bottomRight.longitude &&
            lhs.bottomLeft.latitude == rhs.bottomLeft.latitude &&
            lhs.bottomLeft.longitude == rhs.bottomLeft.longitude
    }
}

public struct FestivalSatelliteOverlay: Codable, Equatable, Sendable {
    public let satV: Int
    public let image: String
    public let format: String
    public let width: Int
    public let height: Int
    public let sizeBytes: Int
    public let sha256: String
    public let bbox: [Double]
    public let coordinates: [[Double]]
    public let source: String
    public let license: String
    public let attribution: String
    public let sceneId: String
    public let capturedAt: String

    public enum CodingKeys: String, CodingKey {
        case satV = "sat_v"
        case image
        case format
        case width
        case height
        case sizeBytes = "size_bytes"
        case sha256
        case bbox
        case coordinates
        case source
        case license
        case attribution
        case sceneId = "scene_id"
        case capturedAt = "captured_at"
    }

    /// Parses the 4 `[lon, lat]` corners (`[TL, TR, BR, BL]`) into WGS84 coordinates.
    public var corners: FestivalSatelliteCorners? {
        guard coordinates.count == 4 else { return nil }
        func coord(_ pair: [Double]) -> CLLocationCoordinate2D? {
            guard pair.count >= 2 else { return nil }
            let lon = pair[0]
            let lat = pair[1]
            guard lon.isFinite, lat.isFinite, (-180.0...180.0).contains(lon), (-90.0...90.0).contains(lat) else {
                return nil
            }
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        guard let tl = coord(coordinates[0]),
              let tr = coord(coordinates[1]),
              let br = coord(coordinates[2]),
              let bl = coord(coordinates[3]) else {
            return nil
        }
        return FestivalSatelliteCorners(topLeft: tl, topRight: tr, bottomRight: br, bottomLeft: bl)
    }

    public static func decode(from data: Data) throws -> FestivalSatelliteOverlay {
        try JSONDecoder().decode(FestivalSatelliteOverlay.self, from: data)
    }

    /// Combined attribution string: shows Copernicus Sentinel + OSM in Satellite mode, OSM in Map mode.
    public static func attributionText(
        mapAttribution: String,
        satelliteAttribution: String?,
        mode: FestivalMapMode
    ) -> String {
        let base = mapAttribution.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mode == .satellite,
              let sat = satelliteAttribution?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sat.isEmpty else {
            return base
        }
        if base.isEmpty {
            return sat
        }
        return "\(sat) · \(base)"
    }
}

public struct FestivalSatelliteAsset: Equatable, Sendable {
    public let overlay: FestivalSatelliteOverlay
    public let imageURL: URL

    /// Loads bundled `nibiru_sentinel2.json` + local image file from `bundle` (100% offline, zero network).
    public static func loadBundled(bundle: Bundle = .main) -> FestivalSatelliteAsset? {
        guard let metaURL = bundle.url(forResource: "nibiru_sentinel2", withExtension: "json"),
              let data = try? Data(contentsOf: metaURL),
              let overlay = try? FestivalSatelliteOverlay.decode(from: data),
              overlay.satV == 1,
              overlay.corners != nil,
              !overlay.attribution.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let imagePath = overlay.image as NSString
        let ext = imagePath.pathExtension
        let name = imagePath.deletingPathExtension
        guard !name.isEmpty,
              !ext.isEmpty,
              let imageURL = bundle.url(forResource: name, withExtension: ext),
              imageURL.isFileURL else {
            return nil
        }
        return FestivalSatelliteAsset(overlay: overlay, imageURL: imageURL)
    }
}
