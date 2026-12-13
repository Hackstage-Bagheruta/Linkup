import CoreLocation
import Foundation
import XCTest
@testable import LinkUp

/// RADAR-INDOOR-1 (5f65ead9): replays core/radar/traces/indoor_fix_vectors.json (core/radar/indoor_fix.mjs)
/// against `IndoorFix.step` / `IndoorFix.effects`.
final class IndoorFixVectorTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // LinkUpTests
        .deletingLastPathComponent() // ios
        .deletingLastPathComponent() // repo root

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("core/radar/traces/indoor_fix_vectors.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func num(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !(v is NSNull) else { return nil }
        return n.doubleValue
    }

    /// Core `normalizeFix`: a missing / non-numeric accuracy is garbage → an invalid sample (NaN).
    private func sample(_ f: [String: Any]) -> IndoorFix.Sample {
        let acc = num(f["accM"]) ?? num(f["horizontalAccuracy"]) ?? num(f["accuracyM"]) ?? .nan
        return IndoorFix.Sample(at: num(f["at"]) ?? .nan, accuracyM: acc,
                                speedAccuracy: num(f["speedAccuracy"]), courseAccuracy: num(f["courseAccuracy"]),
                                provider: f["provider"] as? String, hasGnss: f["hasGnss"] as? Bool)
    }

    func testConstants() throws {
        let c = try XCTUnwrap(try vectors()["constants"] as? [String: Any])
        XCTAssertEqual(num(c["minAccuracyM"]), IndoorFix.minAccuracyM)
        XCTAssertEqual(num(c["sustainedSec"]), IndoorFix.sustainedSec)
        XCTAssertEqual(num(c["maxGapSec"]), IndoorFix.maxGapSec)
    }

    func testCasesReplay() throws {
        let cases = try XCTUnwrap(try vectors()["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 10)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let fixes = try XCTUnwrap(c["fixes"] as? [[String: Any]], name)
            let e = try XCTUnwrap(c["expected"] as? [String: Any], name)
            var state = IndoorFix.State()
            for f in fixes { state = IndoorFix.step(state, sample(f)) }
            XCTAssertEqual(state.approximate, e["approximate"] as? Bool, name)
            XCTAssertEqual(state.approximate ? state.poorSinceSec : nil, num(e["approximateSinceSec"]), name)
            let fx = IndoorFix.effects(approximate: state.approximate)
            XCTAssertEqual(fx.bearingKnown, e["bearingKnown"] as? Bool, name)
            XCTAssertEqual(fx.distanceSource, e["distanceSource"] as? String, name)
        }
    }

    func testRequiredCaseNamesPresent() throws {
        let names = Set(try XCTUnwrap(try vectors()["cases"] as? [[String: Any]]).compactMap { $0["name"] as? String })
        for n in ["indoor_wifi_fix_detected", "outdoor_gnss_ok", "transient_bad_fix_under_20s_ignored"] {
            XCTAssertTrue(names.contains(n), n)
        }
    }

    func testStepReasons() {
        var s = IndoorFix.State()
        let poor = { (t: Double) in IndoorFix.Sample(at: t, accuracyM: 35, speedAccuracy: -1, courseAccuracy: -1) }
        s = IndoorFix.step(s, poor(0)); XCTAssertEqual(s.reason, .poorPending)
        s = IndoorFix.step(s, poor(20)); XCTAssertEqual(s.reason, .gapResetPoorFix) // 20 s gap > 5 s
        for t in stride(from: 21.0, through: 40, by: 1) { s = IndoorFix.step(s, poor(t)) }
        XCTAssertEqual(s.reason, .poorSustained)
        XCTAssertTrue(s.approximate)
        s = IndoorFix.step(s, poor(39)); XCTAssertEqual(s.reason, .outOfOrder)
        XCTAssertTrue(s.approximate)
        s = IndoorFix.step(s, IndoorFix.Sample(at: 41, accuracyM: -1)); XCTAssertEqual(s.reason, .invalidFix)
        s = IndoorFix.step(s, IndoorFix.Sample(at: 42, accuracyM: 5, speedAccuracy: 0.5, courseAccuracy: 10))
        XCTAssertEqual(s.reason, .goodFix)
        XCTAssertFalse(s.approximate)
    }
}

/// AppState wiring: own fixes → F6 state → no bearing, RSSI band distance, "GPS imprecise here".
@MainActor
final class IndoorFixAppStateTests: XCTestCase {
    private func makeApp() -> AppState {
        let defaults = UserDefaults(suiteName: "IndoorFixAppStateTests.\(UUID().uuidString)")!
        return AppState(userDefaults: defaults, dedupStorageURL: nil, messageHistoryStorageURL: nil,
                        anonymousReportKeyStore: InMemoryAnonymousReportKeyStore(seed: Data(repeating: 0x21, count: 32)))
    }

    private func ownFix(at t: Double, acc: Double, wifi: Bool) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: 44.47520, longitude: 26.06900), altitude: 0,
                   horizontalAccuracy: acc, verticalAccuracy: 5, course: wifi ? -1 : 90, courseAccuracy: wifi ? -1 : 10,
                   speed: wifi ? -1 : 1, speedAccuracy: wifi ? -1 : 0.5, timestamp: Date(timeIntervalSince1970: t))
    }

    func testSustainedWifiFixesHideBearingAndUseBluetoothDistance() throws {
        let app = makeApp()
        let ana = Data(hexString: "a1a1a1a1a1a1a1a1")!
        app.pairedFriends = [PairedFriend(id: ana, displayName: "Ana", pairedAt: Date(), ed25519PublicKey: nil,
                                          x25519PublicKey: Data(repeating: 9, count: 32))]
        let t0 = 1_797_065_100.0
        // Friend 120 m north by GPS (good fix), heard at -70 dBm, ~12 m by Bluetooth.
        func seed(_ t: Double) {
            app.locationSharing.debugSetReceivedFix(for: ana, Radar3.ReceivedFix(
                latitude: 44.47628, longitude: 26.06900, accuracyMeters: 30, rxAt: UInt32(t)))
            app.discoveredPeers = [RadarPeer(userId: ana, displayName: "Ana", rawRSSI: -70, smoothedRSSI: -70,
                                             estimatedMeters: 12, lastSeen: Date(timeIntervalSince1970: t),
                                             peripheralId: UUID())]
        }
        // Outdoors: GNSS fixes → not approximate.
        for i in 0...25 {
            let t = t0 + Double(i)
            app.handleLocationFix(ownFix(at: t, acc: 5, wifi: false), now: Date(timeIntervalSince1970: t))
        }
        XCTAssertFalse(app.ownPositionApproximate)
        // Indoors: Wi-Fi-grade fixes (35 m, motion unknown) for 19 s → still pending.
        let t1 = t0 + 26
        for i in 0...19 {
            let t = t1 + Double(i)
            app.handleLocationFix(ownFix(at: t, acc: 35, wifi: true), now: Date(timeIntervalSince1970: t))
        }
        XCTAssertFalse(app.ownPositionApproximate, "19 s is not sustained")
        let t = t1 + 20
        app.handleLocationFix(ownFix(at: t, acc: 35, wifi: true), now: Date(timeIntervalSince1970: t))
        XCTAssertTrue(app.ownPositionApproximate, "20 s of Wi-Fi fixes")

        seed(t)
        let plot = try XCTUnwrap(app.radar6Plot(for: ana, now: Date(timeIntervalSince1970: t))).plot
        XCTAssertFalse(plot.bearingKnown)
        XCTAssertEqual(plot.distanceM, 12, accuracy: 1e-9)
        XCTAssertEqual(plot.label, "~12 m")
        let peer = try XCTUnwrap(app.discoveredPeers.first)
        XCTAssertEqual(app.radar3Hint(for: peer), .gpsImprecise)

        // A good GNSS fix ends it at once.
        app.handleLocationFix(ownFix(at: t + 1, acc: 5, wifi: false), now: Date(timeIntervalSince1970: t + 1))
        XCTAssertFalse(app.ownPositionApproximate)
    }
}
