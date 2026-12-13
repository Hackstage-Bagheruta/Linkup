import Foundation

/// MEET-1 (584a9bee): "Meet here" link line carried as the last line of an ordinary MSG text.
/// Contract: docs/spec/MEET-1.md; shared vectors: core/meet/traces/meet_link_vectors.json.
/// No wire-format change: old clients just show the link line.
public enum MeetLink {
    public static let scheme = "linkup://meet?"
    /// SPEC §5.3 MSG text limit (UTF-8 bytes).
    public static let maxMessageBytes = 280
    public static let ellipsis = "\u{2026}"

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

    /// Integer microdegrees, rounding half away from zero.
    static func micro(_ deg: Double) -> Int64 {
        let m = Int64((abs(deg) * 1e6 + 0.5).rounded(.down))
        return deg < 0 ? -m : m
    }

    static func formatMicro(_ micro: Int64) -> String {
        let absValue = micro.magnitude
        let frac = String(absValue % 1_000_000)
        let padded = String(repeating: "0", count: 6 - frac.count) + frac
        return "\(micro < 0 ? "-" : "")\(absValue / 1_000_000).\(padded)"
    }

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
        var text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let budget = maxMessageBytes - link.utf8.count - 1
        var truncated = false
        if text.utf8.count > budget {
            truncated = true
            let room = budget - ellipsis.utf8.count
            var out = ""
            var used = 0
            for ch in text {
                let size = String(ch).utf8.count
                if used + size > room { break }
                out.append(ch)
                used += size
            }
            text = trimTrailingWhitespace(out) + ellipsis
        }
        let message = text.isEmpty ? link : "\(text)\n\(link)"
        return Formatted(message: message, truncated: truncated)
    }

    // MARK: - Parse

    /// Returns the sentence and place when the LAST line is an exact link inside the festival bounds,
    /// otherwise nil: show the whole text unchanged.
    public static func parse(_ text: String) -> Parsed? {
        let utf8 = Array(text.utf8)
        let cut = utf8.lastIndex(of: 0x0A)
        let lastBytes = cut.map { Array(utf8[($0 + 1)...]) } ?? utf8
        guard let last = String(bytes: lastBytes, encoding: .utf8),
              let place = parseLinkLine(last),
              let lat = Double(place.lat), let lon = Double(place.lon),
              festivalBounds.contains(lat: lat, lon: lon) else {
            return nil
        }
        let head = cut.map { String(decoding: utf8[..<$0], as: UTF8.self) } ?? ""
        return Parsed(sentence: trimTrailingWhitespace(head), place: place)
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

    private static func trimTrailingWhitespace(_ s: String) -> String {
        var out = s
        while let last = out.last, last.isWhitespace { out.removeLast() }
        return out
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
