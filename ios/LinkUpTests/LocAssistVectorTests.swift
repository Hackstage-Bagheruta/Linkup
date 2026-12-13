import Foundation
import XCTest
@testable import LinkUp

/// LOC-ASSIST phase 1 (0fff0301): replays core/radar/traces/assist_vectors.json (core/radar/assist.mjs)
/// against `LocAssist.estimate`: no fix + 1 friend, 3-friend trilateration, stale / weak / imprecise anchors,
/// GPS good -> no assist, indoor-wrong own fix, cap 8, collinear anchors.
final class LocAssistVectorTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // LinkUpTests
        .deletingLastPathComponent() // ios
        .deletingLastPathComponent() // repo root

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("core/radar/traces/assist_vectors.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func num(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !(v is NSNull) else { return nil }
        return n.doubleValue
    }

    func testConstants() throws {
        let c = try XCTUnwrap(try vectors()["constants"] as? [String: Any])
        XCTAssertEqual(num(c["ownMaxAgeSec"]), LocAssist.ownMaxAgeSec)
        XCTAssertEqual(num(c["ownMaxAccuracyM"]), LocAssist.ownMaxAccuracyM)
        XCTAssertEqual(num(c["anchorMaxAgeSec"]), LocAssist.anchorMaxAgeSec)
        XCTAssertEqual(num(c["anchorMaxAccuracyM"]), LocAssist.anchorMaxAccuracyM)
        XCTAssertEqual(num(c["rssiMaxAgeSec"]), LocAssist.rssiMaxAgeSec)
        XCTAssertEqual(num(c["rssiMinDbm"]), LocAssist.rssiMinDbm)
        XCTAssertEqual(num(c["maxAnchors"]), Double(LocAssist.maxAnchors))
        XCTAssertEqual(num(c["iterations"]), Double(LocAssist.iterations))
        XCTAssertEqual(num(c["minAccuracyM"]), LocAssist.minAccuracyM)
    }

    func testCasesReplay() throws {
        let v = try vectors()
        let tol = num(v["float_tolerance"]) ?? 1e-6
        let cases = try XCTUnwrap(v["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 20)
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let input = try XCTUnwrap(c["input"] as? [String: Any])
            let own = (input["own"] as? [String: Any]).map {
                LocAssist.Own(latitude: num($0["lat"]) ?? .nan, longitude: num($0["lon"]) ?? .nan,
                              accuracyM: num($0["accuracyM"]) ?? .nan, ageSec: num($0["age"]) ?? .nan,
                              indoorWrong: ($0["indoorWrong"] as? Bool) ?? false)
            }
            let anchors = try XCTUnwrap(input["anchors"] as? [[String: Any]]).map {
                LocAssist.Anchor(id: $0["id"] as? String ?? "", latitude: num($0["lat"]) ?? .nan,
                                 longitude: num($0["lon"]) ?? .nan, accuracyM: num($0["accuracyM"]) ?? .nan,
                                 rxAt: num($0["rxAt"]) ?? .nan, rssiDbm: num($0["rssiDbm"]) ?? .nan,
                                 rssiAgeSec: num($0["rssiAgeSec"]) ?? .nan, rssiDistanceM: num($0["rssiDistanceM"]) ?? .nan)
            }
            let got = LocAssist.estimate(now: try XCTUnwrap(num(input["now"])), own: own, anchors: anchors)
            guard let exp = c["expected"] as? [String: Any] else {
                XCTAssertNil(got, "\(id): expected no assist")
                continue
            }
            let g = try XCTUnwrap(got, "\(id): expected an estimate")
            XCTAssertEqual(g.latitude, num(exp["lat"]) ?? .nan, accuracy: tol, id)
            XCTAssertEqual(g.longitude, num(exp["lon"]) ?? .nan, accuracy: tol, id)
            XCTAssertEqual(g.accuracyM, num(exp["accuracyM"]) ?? .nan, accuracy: tol, id)
            XCTAssertEqual(g.method.rawValue, exp["method"] as? String, id)
            XCTAssertEqual(g.anchorIds, exp["anchorIds"] as? [String], id)
        }
    }
}
