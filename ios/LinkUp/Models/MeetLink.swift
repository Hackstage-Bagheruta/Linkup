import Foundation

/// MEET-1 (584a9bee): "Meet here" link line carried as the last line of an ordinary MSG text.
/// Contract: docs/spec/MEET-1.md; shared vectors: core/meet/traces/meet_link_vectors.json.
/// No wire-format change: old clients just show the link line.
public enum MeetLink {
    public static let scheme = "linkup://meet?"
    /// SPEC §5.3 MSG text limit (UTF-8 bytes); shared with PIN-1 via `LinkLineCodec`.
    public static let maxMessageBytes = LinkLineCodec.maxMessageBytes
    public static let ellipsis = LinkLineCodec.ellipsis

    /// Festival bounding box (inclusive). Values come from `VenueBounds`, i.e. `fixtures/map/venues.json`
    /// (task 850023c5) — never a literal.
    public struct Bounds: Equatable, Sendable {
        public let minLat: Double
        public let maxLat: Double
        public let minLon: Double
        public let maxLon: Double

        public func contains(lat: Double, lon: Double) -> Bool {
            lat >= minLat && lat <= maxLat && lon >= minLon && lon <= maxLon
        }
    }

    /// The default venue's `selection_bbox` from `venues.json` (`VenueBounds.defaultBox`): the same numbers the
    /// MEET-1 vectors pin, now read from the single source instead of a Swift literal.
    public static let festivalBounds: Bounds = {
        let box = VenueBounds.defaultBox
        return Bounds(minLat: box.minLat, maxLat: box.maxLat, minLon: box.minLon, maxLon: box.maxLon)
    }()

    /// A parsed meeting place. `lat`/`lon` keep the exact 6 dp strings from the message.
    public struct Place: Equatable, Hashable, Sendable {
        public let poiId: String
        public let lat: String
        public let lon: String

        public var latitude: Double { Double(lat) ?? 0 }
        public var longitude: Double { Double(lon) ?? 0 }
    }

    /// A place to send: a festival map feature id and its map coordinates.
    public struct Target: Equatable, Sendable {
        public let poiId: String
        public let latitude: Double
        public let longitude: Double

        public init(poiId: String, latitude: Double, longitude: Double) {
            self.poiId = poiId
            self.latitude = latitude
            self.longitude = longitude
        }

        /// Nil when the place can't be sent as a link (invalid id or outside the festival bounds).
        public init?(feature: FestivalMapFeature) {
            guard let c = feature.geometry.centroidCoordinate else { return nil }
            self.init(poiId: feature.id, latitude: c.latitude, longitude: c.longitude)
            guard (try? MeetLink.formatLink(poiId: poiId, latitude: latitude, longitude: longitude)) != nil else {
                return nil
            }
        }
    }

    public struct Parsed: Equatable, Sendable {
        /// Text before the link line, trailing whitespace removed (may be empty).
        public let sentence: String
        public let place: Place
    }

    public struct Formatted: Equatable, Sendable {
        public let message: String
        public let truncated: Bool
        public var bytes: Int { message.utf8.count }
    }

    public enum FormatError: Error, Equatable {
        case invalidPoi
        case outOfBounds
    }

    // MARK: - Format

    /// Integer microdegrees, rounding half away from zero (shared with PIN-1).
    static func micro(_ deg: Double) -> Int64 { LinkLineCodec.micro(deg) }

    static func formatMicro(_ micro: Int64) -> String { LinkLineCodec.formatMicro(micro) }

    static func isValidPoiId(_ id: String) -> Bool {
        guard (1...64).contains(id.utf8.count) else { return false }
        return id.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
    }

    public static func formatLink(poiId: String, latitude: Double, longitude: Double) throws -> String {
        guard isValidPoiId(poiId) else { throw FormatError.invalidPoi }
        guard latitude.isFinite, longitude.isFinite else { throw FormatError.outOfBounds }
        let lat = formatMicro(micro(latitude))
        let lon = formatMicro(micro(longitude))
        guard let latV = Double(lat), let lonV = Double(lon),
              festivalBounds.contains(lat: latV, lon: lonV) else {
            throw FormatError.outOfBounds
        }
        return "\(scheme)poi=\(poiId)&lat=\(lat)&lon=\(lon)"
    }

    /// Sentence (trimmed) + "\n" + link, within 280 bytes. Only the sentence is cut, on a
    /// grapheme (Character) boundary, with an ellipsis appended. Never the link.
    public static func formatMessage(sentence: String, poiId: String, latitude: Double, longitude: Double) throws -> Formatted {
        let link = try formatLink(poiId: poiId, latitude: latitude, longitude: longitude)
        let composed = LinkLineCodec.compose(sentence: sentence, line: link, maxBytes: maxMessageBytes)
        return Formatted(message: composed.message, truncated: composed.truncated)
    }

    // MARK: - Parse

    /// Returns the sentence and place when the LAST line is an exact link inside the festival bounds,
    /// otherwise nil: show the whole text unchanged.
    public static func parse(_ text: String) -> Parsed? {
        guard let split = LinkLineCodec.splitLastLine(text),
              let place = parseLinkLine(split.last),
              let lat = Double(place.lat), let lon = Double(place.lon),
              festivalBounds.contains(lat: lat, lon: lon) else {
            return nil
        }
        return Parsed(sentence: split.sentence, place: place)
    }

    /// The text to show for a message: the sentence for a valid meet link, the full text otherwise.
    public static func displayText(_ text: String) -> String {
        guard let parsed = parse(text) else { return text }
        return parsed.sentence
    }

    /// One-line preview (conversation list, notification): the sentence, or "Meeting point" for a link alone.
    public static func previewText(_ text: String) -> String {
        guard let parsed = parse(text) else { return text }
        return parsed.sentence.isEmpty ? "Meeting point" : parsed.sentence
    }

    private static func parseLinkLine(_ line: String) -> Place? {
        let prefix = "\(scheme)poi="
        guard line.hasPrefix(prefix) else { return nil }
        let rest = line.dropFirst(prefix.count)
        let parts = rest.components(separatedBy: "&")
        guard parts.count == 3,
              parts[1].hasPrefix("lat="), parts[2].hasPrefix("lon=") else { return nil }
        let poi = parts[0]
        let lat = String(parts[1].dropFirst(4))
        let lon = String(parts[2].dropFirst(4))
        guard isValidPoiId(poi), isCoordinate(lat), isCoordinate(lon) else { return nil }
        return Place(poiId: poi, lat: lat, lon: lon)
    }

    /// `-?\d{1,3}\.\d{6}` in ASCII only.
    private static func isCoordinate(_ s: String) -> Bool {
        var bytes = Array(s.utf8)
        if bytes.first == 0x2D { bytes.removeFirst() }
        guard let dot = bytes.firstIndex(of: 0x2E) else { return false }
        let intPart = bytes[..<dot]
        let fracPart = bytes[(dot + 1)...]
        let isDigit: (UInt8) -> Bool = { $0 >= 0x30 && $0 <= 0x39 }
        return (1...3).contains(intPart.count) && intPart.allSatisfy(isDigit)
            && fracPart.count == 6 && fracPart.allSatisfy(isDigit)
    }
}

/// MEET-1: one "Open on map" tap. The token makes repeated taps on the same place animate again.
public struct MapFocusRequest: Equatable, Sendable {
    public let place: MeetLink.Place
    public let token: UUID

    public init(place: MeetLink.Place, token: UUID = UUID()) {
        self.place = place
        self.token = token
    }
}
