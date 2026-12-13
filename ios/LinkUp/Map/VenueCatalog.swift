import CoreLocation
import Foundation

// MARK: - VENUE-HALO Multi-Venue Catalog & Selection (core/map/venues.mjs parity)

public struct VenueEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let displayName: String
    public let geojson: String
    public let center: [Double]
    public let defaultZoom: Double
    public let bearingDeg: Double
    public let bbox: [Double]
    public let selectionBbox: [Double]
    public let stages: [String]
    public let hasHeatmap: Bool
    public let heatZones: String?
    public let isPlaceholderLocation: Bool

    public enum CodingKeys: String, CodingKey {
        case id
        case name
        case displayName = "display_name"
        case geojson
        case center
        case defaultZoom = "default_zoom"
        case bearingDeg = "bearing_deg"
        case bbox
        case selectionBbox = "selection_bbox"
        case stages
        case hasHeatmap = "has_heatmap"
        case heatZones = "heat_zones"
        case isPlaceholderLocation = "is_placeholder_location"
    }

    public init(
        id: String,
        name: String,
        displayName: String,
        geojson: String,
        center: [Double],
        defaultZoom: Double,
        bearingDeg: Double,
        bbox: [Double],
        selectionBbox: [Double],
        stages: [String],
        hasHeatmap: Bool,
        heatZones: String?,
        isPlaceholderLocation: Bool
    ) {
        self.id = id
        self.name = name
        self.displayName = displayName
        self.geojson = geojson
        self.center = center
        self.defaultZoom = defaultZoom
        self.bearingDeg = bearingDeg
        self.bbox = bbox
        self.selectionBbox = selectionBbox
        self.stages = stages
        self.hasHeatmap = hasHeatmap
        self.heatZones = heatZones
        self.isPlaceholderLocation = isPlaceholderLocation
    }

    public var centerCoordinate: CLLocationCoordinate2D {
        guard center.count >= 2 else {
            return CLLocationCoordinate2D(latitude: 43.964269, longitude: 28.642998)
        }
        return CLLocationCoordinate2D(latitude: center[1], longitude: center[0])
    }
}

public struct VenueCatalogDocument: Codable, Equatable, Sendable {
    public let venuesVersion: Int
    public let defaultVenueId: String
    public let venues: [VenueEntry]

    public enum CodingKeys: String, CodingKey {
        case venuesVersion = "venues_v"
        case defaultVenueId = "default_venue_id"
        case venues
    }

    public init(venuesVersion: Int, defaultVenueId: String, venues: [VenueEntry]) {
        self.venuesVersion = venuesVersion
        self.defaultVenueId = defaultVenueId
        self.venues = venues
    }

    public static func load(from url: URL) throws -> VenueCatalogDocument {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(VenueCatalogDocument.self, from: data)
    }

    /// Loads `venues.json` from the bundle, falling back to the built-in default catalog
    /// when running in unit-test bundles without the post-build resource copy script.
    public static func loadBundled(bundle: Bundle = .main) -> VenueCatalogDocument {
        if let url = bundle.url(forResource: "venues", withExtension: "json"),
           let doc = try? load(from: url),
           !doc.venues.isEmpty {
            return doc
        }
        return fallbackDefault
    }

    public static let fallbackDefault = VenueCatalogDocument(
        venuesVersion: 1,
        defaultVenueId: "nibiru",
        venues: [
            VenueEntry(
                id: "nibiru",
                name: "Nibiru",
                displayName: "NIBIRU (Costinesti-Tuzla, Constanta)",
                geojson: "nibiru.geojson",
                center: [28.642998, 43.964269],
                defaultZoom: 16.5,
                bearingDeg: 0,
                bbox: [28.616575, 43.951519, 28.65606, 43.976042],
                selectionBbox: [28.61, 43.945, 28.665, 43.985],
                stages: ["Garden Stage", "Main Stage"],
                hasHeatmap: true,
                heatZones: "heat_zones.json",
                isPlaceholderLocation: false
            ),
            VenueEntry(
                id: "halo",
                name: "Sala Halo",
                displayName: "Sala Halo",
                geojson: "halo.geojson",
                center: [26.062843, 44.476798],
                defaultZoom: 19.0,
                bearingDeg: 0,
                bbox: [26.062466, 44.476618, 26.06322, 44.476978],
                selectionBbox: [26.056182, 44.472118, 26.069504, 44.481478],
                stages: ["Main Stage"],
                hasHeatmap: false,
                heatZones: nil,
                isPlaceholderLocation: true
            ),
            VenueEntry(
                id: "beach_please",
                name: "Beach Please",
                displayName: "BEACH PLEASE (Costinesti, Constanta)",
                geojson: "nibiru.geojson",
                center: [28.647915, 43.961921],
                defaultZoom: 17.5,
                bearingDeg: 0,
                bbox: [28.646355, 43.960626, 28.649761, 43.963819],
                selectionBbox: [28.645732, 43.960176, 28.650384, 43.964269],
                stages: ["Garden Stage", "Main Stage"],
                hasHeatmap: false,
                heatZones: nil,
                isPlaceholderLocation: false
            ),
        ]
    )
}

public enum VenueSelectionMode: String, Codable, Equatable, Sendable {
    case manual
    case autoGPS = "auto_gps"
    case `default`
}

public struct VenueSelection: Equatable, Sendable {
    public let venue: VenueEntry
    public let venueId: String
    public let mode: VenueSelectionMode
    public let hasHeatmap: Bool
    public let stages: [String]

    public init(venue: VenueEntry, mode: VenueSelectionMode) {
        self.venue = venue
        self.venueId = venue.id
        self.mode = mode
        self.hasHeatmap = venue.hasHeatmap
        self.stages = venue.stages
    }
}

public enum VenueSelector {
    public static let earthRadiusMeters: Double = 6_371_008.8

    public static func haversineMeters(
        lat1: Double,
        lon1: Double,
        lat2: Double,
        lon2: Double
    ) -> Double {
        let toRad: (Double) -> Double = { ($0 * .pi) / 180.0 }
        let dLat = toRad(lat2 - lat1)
        let dLon = toRad(lon2 - lon1)
        let sinDLat = sin(dLat / 2.0)
        let sinDLon = sin(dLon / 2.0)
        let a = sinDLat * sinDLat + cos(toRad(lat1)) * cos(toRad(lat2)) * sinDLon * sinDLon
        let clampedA = min(1.0, max(0.0, a))
        return 2.0 * earthRadiusMeters * atan2(sqrt(clampedA), sqrt(1.0 - clampedA))
    }

    public static func inBbox(lon: Double, lat: Double, bbox: [Double]) -> Bool {
        guard bbox.count == 4 else { return false }
        let west = bbox[0]
        let south = bbox[1]
        let east = bbox[2]
        let north = bbox[3]
        return lon >= west && lon <= east && lat >= south && lat <= north
    }

    public static func selectionBboxAreaDeg2(_ bbox: [Double]) -> Double {
        guard bbox.count == 4 else { return Double.infinity }
        let width = bbox[2] - bbox[0]
        let height = bbox[3] - bbox[1]
        guard width.isFinite, height.isFinite, width >= 0, height >= 0 else { return Double.infinity }
        return width * height
    }

    /// Tightest containing `selection_bbox` for `(lat, lon)`; strict `<` keeps earlier row on exact tie
    /// (matches `pickVenueForFix` in `core/map/venues.mjs` and `VenueBounds.resolveVenueId`).
    public static func pickVenueForFix(_ venues: [VenueEntry], lat: Double, lon: Double) -> VenueEntry? {
        guard lat.isFinite, lon.isFinite else { return nil }
        var best: VenueEntry?
        var bestArea = Double.infinity
        for venue in venues where inBbox(lon: lon, lat: lat, bbox: venue.selectionBbox) {
            let area = selectionBboxAreaDeg2(venue.selectionBbox)
            if area < bestArea {
                bestArea = area
                best = venue
            }
        }
        return best
    }

    public static func selectVenue(
        _ doc: VenueCatalogDocument,
        gpsFix: (lat: Double, lon: Double)? = nil,
        manualVenueId: String? = nil
    ) -> VenueSelection {
        let venues = doc.venues.isEmpty ? VenueCatalogDocument.fallbackDefault.venues : doc.venues

        // 1. Explicit manual picker selection wins.
        if let manualVenueId, !manualVenueId.isEmpty,
           let manual = venues.first(where: { $0.id == manualVenueId }) {
            return VenueSelection(venue: manual, mode: .manual)
        }

        // 2. Automatic selection by GPS: tightest venue whose selection_bbox contains (lon, lat).
        if let gpsFix, let best = pickVenueForFix(venues, lat: gpsFix.lat, lon: gpsFix.lon) {
            return VenueSelection(venue: best, mode: .autoGPS)
        }

        // 3. Default fallback.
        let fallback = venues.first(where: { $0.id == doc.defaultVenueId }) ?? venues[0]
        return VenueSelection(venue: fallback, mode: .default)
    }
}
