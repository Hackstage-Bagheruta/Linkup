import Foundation

/// LOC-ASSIST phase 1 (task 0fff0301, docs/spec/LOC-ASSIST.md): when my own fix is missing, stale, poor or
/// indoor-wrong, estimate where I am from friends that know where they are (their LOC fix + my BLE RSSI
/// distance to them). Pure port of `core/radar/assist.mjs`; replays `core/radar/traces/assist_vectors.json`
/// in `LocAssistVectorTests`.
///
/// The result is LOCAL ONLY: shown on the map as "approximate, via nearby friends" and used for the automatic
/// venue pick. It is never sent in LOC, NET-LOC or any other frame or upload.
public enum LocAssist {
    public static let ownMaxAgeSec: Double = 10
    public static let ownMaxAccuracyM: Double = 50
    public static let anchorMaxAgeSec: Double = 60
    public static let anchorMaxAccuracyM: Double = 30
    public static let rssiMaxAgeSec: Double = 10
    public static let rssiMinDbm: Double = -80
    public static let maxAnchors = 8
    public static let iterations = 20
    public static let minAccuracyM: Double = 3

    public struct Own: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        public var accuracyM: Double
        public var ageSec: Double
        /// LOC-FAR fired: a strong fresh BLE RSSI contradicts a far GPS distance.
        public var indoorWrong: Bool

        public init(latitude: Double, longitude: Double, accuracyM: Double, ageSec: Double, indoorWrong: Bool = false) {
            self.latitude = latitude
            self.longitude = longitude
            self.accuracyM = accuracyM
            self.ageSec = ageSec
            self.indoorWrong = indoorWrong
        }
    }

    public struct Anchor: Equatable, Sendable {
        public var id: String
        public var latitude: Double
        public var longitude: Double
        public var accuracyM: Double
        /// Local receive time of the friend's fix (Unix s).
        public var rxAt: Double
        public var rssiDbm: Double
        public var rssiAgeSec: Double
        public var rssiDistanceM: Double

        public init(id: String, latitude: Double, longitude: Double, accuracyM: Double, rxAt: Double,
                    rssiDbm: Double, rssiAgeSec: Double, rssiDistanceM: Double) {
            self.id = id
            self.latitude = latitude
            self.longitude = longitude
            self.accuracyM = accuracyM
            self.rxAt = rxAt
            self.rssiDbm = rssiDbm
            self.rssiAgeSec = rssiAgeSec
            self.rssiDistanceM = rssiDistanceM
        }
    }

    public enum Method: String, Equatable, Sendable {
        case single
        case multi
    }

    public struct Estimate: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        public var accuracyM: Double
        public var method: Method
        public var anchorIds: [String]
    }

    public static func ownFixUsable(_ own: Own?) -> Bool {
        guard let own else { return false }
        return own.latitude.isFinite && own.longitude.isFinite && own.accuracyM.isFinite && own.ageSec.isFinite &&
            own.accuracyM > 0 && own.accuracyM <= ownMaxAccuracyM &&
            own.ageSec >= 0 && own.ageSec <= ownMaxAgeSec && !own.indoorWrong
    }

    /// Strongest RSSI first (ties: id ascending, code-unit order like JS), at most `maxAnchors`.
    public static func usableAnchors(_ anchors: [Anchor], now: Double) -> [Anchor] {
        let ok = anchors.filter { a in
            [a.latitude, a.longitude, a.accuracyM, a.rxAt, a.rssiDbm, a.rssiAgeSec, a.rssiDistanceM].allSatisfy(\.isFinite) &&
                a.accuracyM > 0 && a.accuracyM <= anchorMaxAccuracyM &&
                now - a.rxAt >= 0 && now - a.rxAt <= anchorMaxAgeSec &&
                a.rssiAgeSec >= 0 && a.rssiAgeSec <= rssiMaxAgeSec &&
                a.rssiDbm >= rssiMinDbm && a.rssiDistanceM >= 0
        }
        let sorted = ok.sorted { x, y in
            if x.rssiDbm != y.rssiDbm { return x.rssiDbm > y.rssiDbm }
            return Array(x.id.utf16).lexicographicallyPrecedes(Array(y.id.utf16))
        }
        return Array(sorted.prefix(maxAnchors))
    }

    /// nil when my own fix is usable (no assist) or no anchor qualifies.
    public static func estimate(now: Double, own: Own?, anchors: [Anchor]) -> Estimate? {
        if ownFixUsable(own) { return nil }
        let use = usableAnchors(anchors, now: now)
        guard let first = use.first else { return nil }
        let ids = use.map(\.id)
        if use.count == 1 {
            return Estimate(latitude: first.latitude, longitude: first.longitude,
                            accuracyM: max(minAccuracyM, first.accuracyM + first.rssiDistanceM),
                            method: .single, anchorIds: ids)
        }
        let rad = Double.pi / 180
        let earthR = 6_371_000.0
        let lat0 = first.latitude
        let lon0 = first.longitude
        let kx = rad * earthR * cos(lat0 * rad)
        let ky = rad * earthR
        struct P { let x: Double; let y: Double; let d: Double; let w: Double; let acc: Double }
        let pts: [P] = use.map { a in
            let sigma = a.accuracyM + max(1, a.rssiDistanceM)
            return P(x: (a.longitude - lon0) * kx, y: (a.latitude - lat0) * ky, d: a.rssiDistanceM,
                     w: 1 / (sigma * sigma), acc: a.accuracyM)
        }
        let sw = pts.reduce(0) { $0 + $1.w }
        var x = pts.reduce(0) { $0 + $1.w * $1.x } / sw
        var y = pts.reduce(0) { $0 + $1.w * $1.y } / sw
        for _ in 0..<iterations {
            var a11 = 0.0, a12 = 0.0, a22 = 0.0, b1 = 0.0, b2 = 0.0
            for p in pts {
                let dx = x - p.x
                let dy = y - p.y
                let r = (dx * dx + dy * dy).squareRoot()
                if r < 1e-6 { continue }
                let ux = dx / r
                let uy = dy / r
                let res = r - p.d
                a11 += p.w * ux * ux
                a12 += p.w * ux * uy
                a22 += p.w * uy * uy
                b1 += p.w * ux * res
                b2 += p.w * uy * res
            }
            let damp = 1e-6 * sw
            a11 += damp
            a22 += damp
            let det = a11 * a22 - a12 * a12
            if !(det > 0) { break }
            let sx = (a22 * b1 - a12 * b2) / det
            let sy = (a11 * b2 - a12 * b1) / det
            x -= sx
            y -= sy
            if (sx * sx + sy * sy).squareRoot() < 1e-4 { break }
        }
        var rss = 0.0
        var accSum = 0.0
        for p in pts {
            let res = ((x - p.x) * (x - p.x) + (y - p.y) * (y - p.y)).squareRoot() - p.d
            rss += p.w * res * res
            accSum += p.w * p.acc
        }
        let acc = max(minAccuracyM, (rss / sw).squareRoot() + accSum / sw)
        return Estimate(latitude: lat0 + y / ky, longitude: lon0 + x / kx, accuracyM: acc, method: .multi, anchorIds: ids)
    }
}
