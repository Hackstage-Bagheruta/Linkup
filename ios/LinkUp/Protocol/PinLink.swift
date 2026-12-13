import Foundation

/// PIN-1: a friend's location as a STATIC pin, shared with explicit consent (human-lead product decision: no
/// continuous tracking). Port of `core/meet/pin_link.mjs`; contract `docs/spec/PIN-1.md`; replayed 1:1 by
/// `PinLinkTests` against `core/meet/traces/pin_vectors.json`.
///
/// Three link lines, each the LAST line of an ordinary end-to-end encrypted direct MSG text (no wire change):
///
///     linkup://pin?lat=<6dp>&lon=<6dp>&acc=<1..999>&t=<unix s>   a pin from the sender's OWN fix
///     linkup://pinreq                                             "send me your location"
///     linkup://pinreq?decline                                     "no" (no coordinates)
///
/// Reused, not re-derived: 6 dp rounding and the 280-byte composer (`LinkLineCodec`, shared with MEET-1), venue
/// admission and attribution (`VenueBounds`, i.e. every `selection_bbox` in `fixtures/map/venues.json`), distance
/// and bearing (`RadarDirectionMath`, the helpers the radar and FIND-COMPASS use).
///
/// Privacy: nothing here logs; a pin lives only in the message history and in RAM.
public enum PinLink {
    public static let pinScheme = "linkup://pin?"
    public static let requestLine = "linkup://pinreq"
    public static let declineLine = "linkup://pinreq?decline"
    public static let maxMessageBytes = LinkLineCodec.maxMessageBytes
    public static let minAccM = 1
    public static let maxAccM = 999
    public static let maxT: Int64 = 9_999_999_999
    /// A pin is usable for this long after its own `t` (inclusive).
    public static let ttlSec: Double = 1800
    /// A pin whose `t` is at most this far ahead of the receiver's clock is still accepted (inclusive).
    public static let futureSkewSec: Double = 300
    /// PIN-1 v1.1 (human lead): the arrow is always shown outside this radius (raw metres, inclusive).
    public static let arrivedM: Double = 3
    /// PIN-1 v1.1: inside this radius BLE proximity is shown next to the arrow (`bleCloseRange`).
    public static let bleHandoffM: Double = 15

    /// Suggested default sentences (editable, English), PIN-1 §2.4.
    public static let defaultPinSentence = "Here I am"
    public static let defaultRequestSentence = "Where are you?"
    public static let defaultDeclineSentence = "Not sharing my location right now."

    public enum Labels {
        public static let expired = "Pin expired"
        public static let future = "Pin not valid yet"
        public static let noFix = "Waiting for your location"
    }

    /// The venue bounds of this build, decoded once (`VenueBounds.bundled` reads the bundle on every call).
    public static let venueBoxes: [VenueBounds.Box] = VenueBounds.bundled

    // MARK: - Types

    /// The sender's OWN fix: degrees, horizontal accuracy (m), fix timestamp (unix s).
    public struct Fix: Equatable, Sendable {
        public var lat: Double
        public var lon: Double
        public var accM: Double
        public var t: Double

        public init(lat: Double, lon: Double, accM: Double, t: Double) {
            self.lat = lat
            self.lon = lon
            self.accM = accM
            self.t = t
        }
    }

    /// Refusal reasons a sender must produce (§2.2); raw values are the contract spellings.
    public enum FormatError: String, Error, Equatable, Sendable {
        case invalidCoordinate = "invalid_coordinate"
        case outOfBounds = "out_of_bounds"
        case invalidAccuracy = "invalid_accuracy"
        case accuracyTooPoor = "accuracy_too_poor"
        case invalidTime = "invalid_time"
        case staleFix = "stale_fix"
        case futureFix = "future_fix"
    }

    /// A parsed pin. `lat`/`lon` keep the exact 6 dp strings from the message.
    public struct Pin: Equatable, Hashable, Sendable {
        public let lat: String
        public let lon: String
        public let acc: Int
        public let t: Int64
        public let venueId: String?

        public var latitude: Double { Double(lat) ?? .nan }
        public var longitude: Double { Double(lon) ?? .nan }
    }

    public enum Kind: String, Equatable, Sendable {
        case pin, request, decline
    }

    public struct Parsed: Equatable, Sendable {
        public let kind: Kind
        /// Text before the link line, trailing whitespace removed (may be empty). Plain text, never linkified.
        public let sentence: String
        /// Non-nil iff `kind == .pin`.
        public let pin: Pin?
    }

    public enum Status: String, Equatable, Sendable {
        case fresh, expired, future
    }

    public enum GuidanceState: String, Equatable, Sendable {
        case arrow, arrived, expired
        case noFix = "no_fix"
    }

    public struct Guidance: Equatable, Sendable {
        public let state: GuidanceState
        /// Degrees clockwise from TRUE north, 0.1° steps; non-nil iff `state == .arrow`.
        public let bearingDeg: Double?
        /// Display-rounded metres; non-nil for `.arrow` and `.arrived`.
        public let distanceM: Double?
        /// `d <= bleHandoffM` for `.arrow` / `.arrived`, false otherwise (PIN-1 v1.1).
        public let bleCloseRange: Bool
        public let label: String

        public init(state: GuidanceState, bearingDeg: Double?, distanceM: Double?, bleCloseRange: Bool = false,
                    label: String) {
            self.state = state
            self.bearingDeg = bearingDeg
            self.distanceM = distanceM
            self.bleCloseRange = bleCloseRange
            self.label = label
        }
    }

    // MARK: - Send

    /// Sender: whole metres, rounded UP so the "arrived" radius never understates the uncertainty.
    public static func accToWire(_ accM: Double) throws -> Int {
        guard accM.isFinite, accM > 0 else { throw FormatError.invalidAccuracy }
        let acc = max(Double(minAccM), accM.rounded(.up))
        guard acc <= Double(maxAccM) else { throw FormatError.accuracyTooPoor }
        return Int(acc)
    }

    /// Sender: the fix's own timestamp, floored to whole unix seconds.
    public static func tToWire(_ tSec: Double) throws -> Int64 {
        guard tSec.isFinite else { throw FormatError.invalidTime }
        let t = tSec.rounded(.down)
        guard t >= 1, t <= Double(maxT) else { throw FormatError.invalidTime }
        return Int64(t)
    }

    /// fresh / expired / future for a pin time `t` at the receiver's clock `now` (both unix seconds).
    public static func status(t: Int64, now: Double) -> Status {
        let td = Double(t)
        if now - td > ttlSec { return .expired }
        if td - now > futureSkewSec { return .future }
        return .fresh
    }

    /// The pin line for the sender's OWN fix. Throws `FormatError` (checked in the reference's order).
    public static func formatPinLine(_ fix: Fix, now: Double, boxes: [VenueBounds.Box] = venueBoxes) throws -> String {
        guard fix.lat.isFinite, fix.lon.isFinite else { throw FormatError.invalidCoordinate }
        let latE6 = LinkLineCodec.micro(fix.lat)
        let lonE6 = LinkLineCodec.micro(fix.lon)
        guard inAnyVenue(latE6: latE6, lonE6: lonE6, boxes: boxes) else { throw FormatError.outOfBounds }
        let acc = try accToWire(fix.accM)
        let t = try tToWire(fix.t)
        guard now.isFinite else { throw FormatError.invalidTime }
        switch status(t: t, now: now) {
        case .expired: throw FormatError.staleFix
        case .future: throw FormatError.futureFix
        case .fresh: break
        }
        return "\(pinScheme)lat=\(LinkLineCodec.formatMicro(latE6))&lon=\(LinkLineCodec.formatMicro(lonE6))"
            + "&acc=\(acc)&t=\(t)"
    }

    /// Full MSG text carrying a pin (sentence cut to fit 280 bytes, the line never).
    public static func formatPinMessage(sentence: String, fix: Fix, now: Double,
                                        boxes: [VenueBounds.Box] = venueBoxes) throws -> LinkLineCodec.Composed {
        LinkLineCodec.compose(sentence: sentence, line: try formatPinLine(fix, now: now, boxes: boxes),
                              maxBytes: maxMessageBytes)
    }

    /// Full MSG text carrying a location request. No coordinates.
    public static func formatRequestMessage(sentence: String) -> LinkLineCodec.Composed {
        LinkLineCodec.compose(sentence: sentence, line: requestLine, maxBytes: maxMessageBytes)
    }

    /// Full MSG text declining a request. No coordinates.
    public static func formatDeclineMessage(sentence: String) -> LinkLineCodec.Composed {
        LinkLineCodec.compose(sentence: sentence, line: declineLine, maxBytes: maxMessageBytes)
    }

    // MARK: - Receive

    /// Time-independent parse of a received MSG text. Only the LAST line is looked at and it must be byte-identical
    /// to what a sender produces (canonical 6 dp, no leading zeros, no -0, in a venue). nil → show the whole text.
    public static func parse(_ text: String, boxes: [VenueBounds.Box] = venueBoxes) -> Parsed? {
        guard let split = LinkLineCodec.splitLastLine(text) else { return nil }
        if split.last == requestLine { return Parsed(kind: .request, sentence: split.sentence, pin: nil) }
        if split.last == declineLine { return Parsed(kind: .decline, sentence: split.sentence, pin: nil) }
        guard let pin = parsePinLine(split.last, boxes: boxes) else { return nil }
        return Parsed(kind: .pin, sentence: split.sentence, pin: pin)
    }

    private static func parsePinLine(_ line: String, boxes: [VenueBounds.Box]) -> Pin? {
        guard line.hasPrefix(pinScheme) else { return nil }
        let parts = line.dropFirst(pinScheme.count).components(separatedBy: "&")
        guard parts.count == 4,
              parts[0].hasPrefix("lat="), parts[1].hasPrefix("lon="),
              parts[2].hasPrefix("acc="), parts[3].hasPrefix("t=") else { return nil }
        let latS = String(parts[0].dropFirst(4))
        let lonS = String(parts[1].dropFirst(4))
        let accS = String(parts[2].dropFirst(4))
        let tS = String(parts[3].dropFirst(2))
        guard isCoordinate(latS), isCoordinate(lonS),
              isPositiveInteger(accS, maxDigits: 3), isPositiveInteger(tS, maxDigits: 10),
              let latV = Double(latS), let lonV = Double(lonS),
              let acc = Int(accS), let t = Int64(tS) else { return nil }
        let latE6 = LinkLineCodec.micro(latV)
        let lonE6 = LinkLineCodec.micro(lonV)
        // Canonical form only: "043.964269", "-0.000000" and the like are not what a sender writes.
        guard LinkLineCodec.formatMicro(latE6) == latS, LinkLineCodec.formatMicro(lonE6) == lonS,
              inAnyVenue(latE6: latE6, lonE6: lonE6, boxes: boxes) else { return nil }
        return Pin(lat: latS, lon: lonS, acc: acc, t: t,
                   venueId: VenueBounds.resolveVenueId(lat: Double(latE6) / 1e6, lon: Double(lonE6) / 1e6, in: boxes))
    }

    /// Inclusive, in integer microdegrees (core `inAnyVenueBounds`).
    static func inAnyVenue(latE6: Int64, lonE6: Int64, boxes: [VenueBounds.Box]) -> Bool {
        boxes.contains {
            latE6 >= Int64($0.minLatE6) && latE6 <= Int64($0.maxLatE6)
                && lonE6 >= Int64($0.minLonE6) && lonE6 <= Int64($0.maxLonE6)
        }
    }

    /// `-?\d{1,3}\.\d{6}` in ASCII only.
    private static func isCoordinate(_ s: String) -> Bool {
        var bytes = Array(s.utf8)
        if bytes.first == 0x2D { bytes.removeFirst() }
        guard let dot = bytes.firstIndex(of: 0x2E) else { return false }
        let intPart = bytes[..<dot]
        let fracPart = bytes[(dot + 1)...]
        return (1...3).contains(intPart.count) && intPart.allSatisfy(isDigit)
            && fracPart.count == 6 && fracPart.allSatisfy(isDigit)
    }

    /// `[1-9]\d{0,maxDigits-1}` in ASCII only.
    private static func isPositiveInteger(_ s: String, maxDigits: Int) -> Bool {
        let bytes = Array(s.utf8)
        guard (1...maxDigits).contains(bytes.count), bytes.allSatisfy(isDigit) else { return false }
        return bytes[0] != 0x30
    }

    private static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }

    // MARK: - Compass guidance (§5)

    /// `Math.sign(x) * Math.floor(Math.abs(x) + 0.5)`, exactly as core `roundHalfAway`.
    static func roundHalfAway(_ x: Double) -> Double {
        let r = (abs(x) + 0.5).rounded(.down)
        return x < 0 ? -r : r
    }

    /// < 100 m to 1 m, < 1000 m to 10 m, otherwise to 100 m (half away from zero, on the raw value).
    public static func roundDistanceM(_ d: Double) -> Double {
        if d < 100 { return roundHalfAway(d) }
        if d < 1000 { return roundHalfAway(d / 10) * 10 }
        return roundHalfAway(d / 100) * 100
    }

    /// "8 m", "240 m", "1.2 km" from an already rounded distance.
    public static func formatDistance(_ roundedM: Double) -> String {
        if roundedM < 1000 { return "\(Int64(roundedM)) m" }
        let tenths = Int64(roundHalfAway(roundedM / 100))
        return "\(tenths / 10).\(tenths % 10) km"
    }

    /// True-north bearing rounded to 0.1° (half away), 360.0 folded to 0.0.
    public static func roundBearingDeg(_ b: Double) -> Double {
        let r = roundHalfAway(b * 10) / 10
        return r >= 360 ? 0 : r
    }

    /// The `arrived` rule on the raw distance: inclusive, `d <= arrivedM` (§5 row 3, core `isArrived`).
    public static func isArrived(d: Double) -> Bool {
        d <= arrivedM
    }

    /// The `bleCloseRange` rule on the raw distance: inclusive, `d <= bleHandoffM` (§5 rows 3-4, core `isBleClose`).
    public static func isBleClose(d: Double) -> Bool {
        d <= bleHandoffM
    }

    /// Compass guidance from the receiver's LIVE position toward a static pin. Takes no heading: the screen arrow
    /// is `bearingDeg − true heading`. A non-finite `now` fails closed as `expired` (never an arrow).
    public static func guidance(ownLat: Double?, ownLon: Double?, ownAccM: Double?, pin: Pin?, now: Double) -> Guidance {
        let st: Status = pin.map { status(t: $0.t, now: now) } ?? .expired
        guard let pin, st == .fresh, now.isFinite else {
            return Guidance(state: .expired, bearingDeg: nil, distanceM: nil,
                            label: st == .future ? Labels.future : Labels.expired)
        }
        guard let lat = ownLat, let lon = ownLon, let acc = ownAccM,
              lat.isFinite, lon.isFinite, acc.isFinite, acc > 0 else {
            return Guidance(state: .noFix, bearingDeg: nil, distanceM: nil, label: Labels.noFix)
        }
        let pinLat = pin.latitude
        let pinLon = pin.longitude
        let d = RadarDirectionMath.haversineDistanceMeters(lat1: lat, lon1: lon, lat2: pinLat, lon2: pinLon)
        let distanceM = roundDistanceM(d)
        let close = isBleClose(d: d)
        if isArrived(d: d) {
            return Guidance(state: .arrived, bearingDeg: nil, distanceM: distanceM, bleCloseRange: close,
                            label: "You're right here (~\(formatDistance(distanceM)))")
        }
        let bearing = RadarDirectionMath.initialBearingDegrees(lat1: lat, lon1: lon, lat2: pinLat, lon2: pinLon)
        return Guidance(state: .arrow, bearingDeg: roundBearingDeg(bearing), distanceM: distanceM,
                        bleCloseRange: close, label: "~\(formatDistance(distanceM)) away")
    }

    // MARK: - Display helpers

    /// "just now" under a minute (also for a pin up to the skew ahead), else "N min ago".
    public static func ageText(t: Int64, now: Double) -> String {
        let age = now - Double(t)
        guard age.isFinite, age >= 60 else { return "just now" }
        return "\(Int(age / 60)) min ago"
    }

    /// One-line preview (conversation list, notification) for a PIN-1 message, nil for anything else.
    public static func previewText(_ text: String) -> String? {
        guard let parsed = parse(text) else { return nil }
        if !parsed.sentence.isEmpty { return parsed.sentence }
        switch parsed.kind {
        case .pin: return "Location pin"
        case .request: return "Location request"
        case .decline: return "Declined"
        }
    }

    /// Among one friend's messages (in history order), the latest FRESH pin: largest `t`, on a tie the later
    /// message. Expired and future pins are ignored (§4.3).
    public static func latestFreshPin(in texts: [String], now: Double,
                                      boxes: [VenueBounds.Box] = venueBoxes) -> (pin: Pin, sentence: String)? {
        var best: (pin: Pin, sentence: String)?
        for text in texts {
            guard let parsed = parse(text, boxes: boxes), let pin = parsed.pin,
                  status(t: pin.t, now: now) == .fresh else { continue }
            if let current = best, pin.t < current.pin.t { continue }
            best = (pin, parsed.sentence)
        }
        return best
    }
}
