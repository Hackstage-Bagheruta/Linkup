import Foundation

/// VENUE-HALO / task 850023c5: the venue bounds the report and meet-link paths accept a fix in.
///
/// ONE truth, same as core: `fixtures/map/venues.json`. `ios/project.yml` already copies that file into the app
/// bundle as `venues.json` (post-build "Bundle MAP-v1 GeoJSON"), and `VenueCatalogDocument.loadBundled()` decodes
/// it, so nothing here is a Swift literal — mirrors `core/reports/venue_bounds.mjs` (`VENUE_BOUNDS`).
///
/// Field used: each venue's `selection_bbox` = [west, south, east, north] (inclusive), the box the venue picker
/// also uses for automatic selection. The tighter `bbox` is the rendered map extent, not an admission bound.
///
/// Android STILL HARDCODES this list in
/// `android/app/src/main/java/org/linkup/app/protocol/ReportProtocol.kt`
/// (`ReportConstants.VENUE_BOUNDS`, plus `MIN_LAT`/`MAX_LAT`/`MIN_LON`/`MAX_LON` and their `*_E6` twins) and in
/// `android/app/src/main/java/org/linkup/app/ui/MeetLinkCodec.kt` (`MIN_LAT`, `MAX_LAT`); the Android owner can
/// delete those literals and read `venues.json` instead.
public enum VenueBounds {

    /// One venue's admission bounds, in degrees plus the wire grid's integer microdegrees.
    public struct Box: Equatable, Sendable {
        public let venueId: String
        public let name: String
        public let minLat: Double
        public let maxLat: Double
        public let minLon: Double
        public let maxLon: Double

        public func contains(lat: Double, lon: Double) -> Bool {
            guard lat.isFinite, lon.isFinite else { return false }
            return lat >= minLat && lat <= maxLat && lon >= minLon && lon <= maxLon
        }

        /// Coordinate-space area of this `selection_bbox`, used to break overlap ties by tightest box
        /// (e.g. `beach_please` nested inside `nibiru`'s Costinești selection box).
        public var areaDeg2: Double {
            max(0, maxLat - minLat) * max(0, maxLon - minLon)
        }

        public var minLatE6: Int32 { VenueBounds.toMicroE6(minLat) }
        public var maxLatE6: Int32 { VenueBounds.toMicroE6(maxLat) }
        public var minLonE6: Int32 { VenueBounds.toMicroE6(minLon) }
        public var maxLonE6: Int32 { VenueBounds.toMicroE6(maxLon) }
    }

    /// Integer microdegrees, half away from zero — the same rule as `IssueReportRules.toMicro` and core
    /// `toMicroE6`, so the degrees and E6 comparisons can never disagree.
    public static func toMicroE6(_ deg: Double) -> Int32 {
        guard deg.isFinite else { return 0 }
        let micro = Int32((abs(deg) * 1e6 + 0.5).rounded(.down))
        return deg < 0 ? -micro : micro
    }

    /// Bounds for every venue in a `venues.json` document, in file order. A venue without a usable
    /// `selection_bbox` is skipped (the fixture is validated by `tools/map/build_venues.py` and by the core test
    /// `core/reports/venue_bounds.test.mjs`, which fails loudly instead of widening the festival).
    public static func boxes(from document: VenueCatalogDocument) -> [Box] {
        document.venues.compactMap { venue -> Box? in
            let bbox = venue.selectionBbox
            guard bbox.count == 4 else { return nil }
            let (west, south, east, north) = (bbox[0], bbox[1], bbox[2], bbox[3])
            guard west.isFinite, south.isFinite, east.isFinite, north.isFinite,
                  south <= north, west <= east else { return nil }
            return Box(venueId: venue.id, name: venue.name,
                       minLat: south, maxLat: north, minLon: west, maxLon: east)
        }
    }

    /// The bounds shipped in this build (the bundle copy of `fixtures/map/venues.json`).
    /// `loadBundled()` falls back to its in-code catalog only when the bundle has no `venues.json` (unit-test
    /// bundles that skip the post-build copy); `VenueBoundsTests` asserts the bundle copy equals the fixture.
    public static var bundled: [Box] {
        let loaded = Self.boxes(from: VenueCatalogDocument.loadBundled())
        return loaded.isEmpty ? Self.boxes(from: VenueCatalogDocument.fallbackDefault) : loaded
    }

    /// The bounds of `venues.json`'s `default_venue_id` (Nibiru), the box MEET-1 and the report vectors use.
    public static var defaultBox: Box {
        let document = VenueCatalogDocument.loadBundled()
        let all = boxes(from: document)
        if let match = all.first(where: { $0.venueId == document.defaultVenueId }) { return match }
        if let first = all.first { return first }
        // Never shipped: a catalog without one usable `selection_bbox`. Fail closed (reject every fix) instead
        // of trapping; `core/reports/venue_bounds.test.mjs` and `VenueBoundsTests` catch the fixture long before.
        return Box(venueId: document.defaultVenueId, name: "default",
                   minLat: 0, maxLat: 0, minLon: 0, maxLon: 0)
    }

    /// One venue's bounds, or `nil` for an unknown id.
    public static func box(for venueId: String, in boxes: [Box] = VenueBounds.bundled) -> Box? {
        boxes.first { $0.venueId == venueId }
    }

    /// True when the fix is inside ANY venue we accept reports for (task 850023c5: Nibiru or Sala Halo).
    public static func contains(lat: Double, lon: Double, in boxes: [Box] = VenueBounds.bundled) -> Bool {
        boxes.contains { $0.contains(lat: lat, lon: lon) }
    }

    /// Wire form: true when `(latE6, lonE6)` is inside ANY venue's `selection_bbox` (inclusive).
    public static func contains(latE6: Int32, lonE6: Int32, in boxes: [Box] = VenueBounds.bundled) -> Bool {
        let lat = Double(latE6) / 1e6
        let lon = Double(lonE6) / 1e6
        return contains(lat: lat, lon: lon, in: boxes)
    }

    /// Venue ids whose `selection_bbox` contains `(latE6, lonE6)`, in `venues.json` order.
    public static func venueIdsInside(latE6: Int32, lonE6: Int32, in boxes: [Box] = VenueBounds.bundled) -> [String] {
        let lat = Double(latE6) / 1e6
        let lon = Double(lonE6) / 1e6
        return boxes.filter { $0.contains(lat: lat, lon: lon) }.map(\.venueId)
    }

    /// Canonical venue attribution for a fix: the tightest containing `selection_bbox` (smallest `areaDeg2`,
    /// deterministic tie-break by `venues.json` order), or `nil` when outside all venues.
    /// Mirrors `core/reports/venue_bounds.mjs` `resolveVenueId` and `VenueSelector.selectVenue` step 2.
    public static func resolveVenueId(lat: Double, lon: Double, in boxes: [Box] = VenueBounds.bundled) -> String? {
        var best: Box?
        for box in boxes where box.contains(lat: lat, lon: lon) {
            if let current = best {
                if box.areaDeg2 < current.areaDeg2 {
                    best = box
                }
            } else {
                best = box
            }
        }
        return best?.venueId
    }

    /// Wire form of `resolveVenueId(lat:lon:in:)`.
    public static func resolveVenueId(latE6: Int32, lonE6: Int32, in boxes: [Box] = VenueBounds.bundled) -> String? {
        resolveVenueId(lat: Double(latE6) / 1e6, lon: Double(lonE6) / 1e6, in: boxes)
    }
}
