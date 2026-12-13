import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

/// RADAR-3 (docs/spec/RADAR-3.md): replays core/radar/traces/radar3_vectors.json and checks the
/// LocationSharingEngine (LOC 0x04 crypto, v1.3.1 flags, seq replay, RAM state, no coordinates in logs).
final class Radar3VectorTests: XCTestCase {
    // MARK: - Fixtures

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // LinkUpTests
        .deletingLastPathComponent() // ios
        .deletingLastPathComponent() // repo root

    private func loadJSON(_ relative: String) throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent(relative))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func vectors() throws -> [String: Any] { try loadJSON("core/radar/traces/radar3_vectors.json") }

    private func testKeys() throws -> (a: DeviceKeyStore, b: DeviceKeyStore) {
        let keys = try XCTUnwrap(try loadJSON("fixtures/ble-v1.3.json")["test_keys"] as? [String: Any])
        func store(_ x: String, _ ed: String) throws -> DeviceKeyStore {
            let xHex = try XCTUnwrap((keys[x] as? [String: Any])?["private_hex"] as? String)
            let edHex = try XCTUnwrap((keys[ed] as? [String: Any])?["seed_hex"] as? String)
            return try DeviceKeyStore(
                ed25519SeedData: try XCTUnwrap(Data(hexString: edHex)),
                x25519PrivateData: try XCTUnwrap(Data(hexString: xHex))
            )
        }
        return (try store("x25519_a", "ed25519_a"), try store("x25519_b", "ed25519_b"))
    }

    private let idA = Data(hexString: "a1a1a1a1a1a1a1a1")!
    private let idB = Data(hexString: "b2b2b2b2b2b2b2b2")!

    private func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
    private func u32(_ v: Any?) -> UInt32? { (v as? NSNumber)?.uint32Value }

    private func plaintext(_ f: [String: Any]) throws -> LocPlaintext {
        LocPlaintext(
            latE7: Int32(try XCTUnwrap(num(f["latE7"]))),
            lonE7: Int32(try XCTUnwrap(num(f["lonE7"]))),
            accuracyDm: UInt16(try XCTUnwrap(num(f["accuracyDm"]))),
            seq: try XCTUnwrap(u32(f["seq"])),
            locFlags: UInt8(try XCTUnwrap(num(f["flags"])))
        )
    }

    // MARK: - Vectors

    func testQuantizeVectors() throws {
        let cases = try XCTUnwrap(try vectors()["quantize"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let input = try XCTUnwrap(c["input"] as? [String: Any])
            let expected = try XCTUnwrap(c["expected"] as? [String: Any])
            let deg = try XCTUnwrap(num(input["deg"]))
            let acc = try XCTUnwrap(num(input["accM"]))
            XCTAssertEqual(Int64(Radar3.quantizeE7(deg)), Int64(try XCTUnwrap(num(expected["e7"]))), "\(deg)")
            XCTAssertEqual(Int(Radar3.accuracyDm(acc)), Int(try XCTUnwrap(num(expected["accuracy_dm"]))), "\(acc)")
        }
    }

    func testPlaintextVectors() throws {
        let v = try vectors()
        for c in try XCTUnwrap(v["plaintext"] as? [[String: Any]]) {
            let id = c["id"] as? String ?? "?"
            let p = try plaintext(try XCTUnwrap(c["fields"] as? [String: Any]))
            XCTAssertEqual(p.encode().hexString, c["plaintext_hex"] as? String, id)
            let decoded = try LocPlaintext.decode(try XCTUnwrap(Data(hexString: try XCTUnwrap(c["plaintext_hex"] as? String))))
            XCTAssertEqual(decoded, p, id)
            XCTAssertNil(decoded.validationError, id)
        }
        for c in try XCTUnwrap(v["plaintext_errors"] as? [[String: Any]]) {
            let id = c["id"] as? String ?? "?"
            let decoded = try LocPlaintext.decode(try XCTUnwrap(Data(hexString: try XCTUnwrap(c["plaintext_hex"] as? String))))
            XCTAssertEqual(decoded.validationError, c["expected_error"] as? String, id)
        }
    }

    func testAeadVectorsDecryptAndAcceptedByEngine() throws {
        let v = try vectors()
        let keys = try testKeys()
        for c in try XCTUnwrap(v["aead"] as? [[String: Any]]) {
            let id = c["id"] as? String ?? "?"
            let src = try XCTUnwrap(Data(hexString: try XCTUnwrap(c["src_id"] as? String)))
            let receiverKeys = src == idA ? keys.b : keys.a
            let senderKeys = src == idA ? keys.a : keys.b
            let receiverId = src == idA ? idB : idA
            let frame = try LinkUpFrame.decode(try XCTUnwrap(Data(hexString: try XCTUnwrap(c["frame_hex"] as? String))))
            XCTAssertEqual(frame.type, .loc, id)
            let engine = LocationSharingEngine(ownId: receiverId, deviceKeys: receiverKeys)
            let now = frame.createdAt + 1
            guard case let .accepted(peerId, p, _) = engine.handleIncomingLocFrame(
                frame, senderX25519PublicKey: senderKeys.x25519PublicKeyData, now: now
            ) else {
                return XCTFail("\(id) must be accepted")
            }
            XCTAssertEqual(peerId, src, id)
            XCTAssertEqual(p.encode().hexString, c["plaintext_hex"] as? String, id)
            // Wrong key (receiver's own public key) fails AEAD.
            let other = LocationSharingEngine(ownId: receiverId, deviceKeys: receiverKeys)
            XCTAssertEqual(
                other.handleIncomingLocFrame(frame, senderX25519PublicKey: receiverKeys.x25519PublicKeyData, now: now),
                .drop(.badAEAD), id
            )
        }
    }

    func testAeadDropUnknownFlagDoesNotAdvanceSeq() throws {
        let v = try vectors()
        let keys = try testKeys()
        let drop = try XCTUnwrap((v["aead_drop"] as? [[String: Any]])?.first)
        let bad = try LinkUpFrame.decode(try XCTUnwrap(Data(hexString: try XCTUnwrap(drop["frame_hex"] as? String))))
        let engine = LocationSharingEngine(ownId: idB, deviceKeys: keys.b)
        XCTAssertEqual(
            engine.handleIncomingLocFrame(bad, senderX25519PublicKey: keys.a.x25519PublicKeyData, now: bad.createdAt + 1),
            .drop(.invalidFlags)
        )
        // The bad frame carried seq 4; a valid seq 2 frame from A is still accepted afterwards.
        let good = try XCTUnwrap((v["aead"] as? [[String: Any]])?.first { $0["id"] as? String == "a_radar_open_coords_req" })
        let goodFrame = try LinkUpFrame.decode(try XCTUnwrap(Data(hexString: try XCTUnwrap(good["frame_hex"] as? String))))
        guard case .accepted = engine.handleIncomingLocFrame(
            goodFrame, senderX25519PublicKey: keys.a.x25519PublicKeyData, now: goodFrame.createdAt + 1
        ) else {
            return XCTFail("seq must not have advanced on the invalid-flags frame")
        }
    }

    func testSenderVectors() throws {
        let cases = try XCTUnwrap(try vectors()["sender"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 18)
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let i = try XCTUnwrap(c["input"] as? [String: Any])
            let e = try XCTUnwrap(c["expected"] as? [String: Any])
            let fix = (i["ownFix"] as? [String: Any]).map {
                Radar3.OwnFixState(ageSec: num($0["age"]) ?? 0, accuracyMeters: num($0["accuracyM"]) ?? 0)
            }
            let input = Radar3.SenderInput(
                now: try XCTUnwrap(u32(i["now"])),
                sharingEnabled: i["sharingEnabled"] as? Bool ?? false,
                radarOpen: i["radarOpen"] as? Bool ?? false,
                appForeground: i["appForeground"] as? Bool ?? false,
                backgroundLocation: i["backgroundLocation"] as? Bool ?? false,
                friendHasKey: i["friendHasKey"] as? Bool ?? false,
                friendSeenAgo: num(i["friendSeenAgo"]),
                lastTxAt: u32(i["lastTxAt"]),
                reqUntil: u32(i["reqUntil"]),
                ownFix: fix
            )
            let expected: Radar3.SenderDecision
            if e["send"] as? Bool == true {
                expected = .send(
                    flags: UInt8(try XCTUnwrap(num(e["flags"]))),
                    coords: e["coords"] as? Bool ?? false,
                    intervalSec: try XCTUnwrap(u32(e["intervalSec"]))
                )
            } else {
                expected = .skip(reason: try XCTUnwrap(e["reason"] as? String))
            }
            XCTAssertEqual(Radar3.senderDecision(input), expected, id)
        }
    }

    func testStopVectors() throws {
        for c in try XCTUnwrap(try vectors()["stop"] as? [[String: Any]]) {
            let i = try XCTUnwrap(c["input"] as? [String: Any])
            let friends = try XCTUnwrap(i["friends"] as? [[String: Any]]).map { f in
                Radar3.StopCandidate(
                    id: Data(hexString: f["id"] as? String ?? "") ?? Data(),
                    hasKey: f["hasKey"] as? Bool ?? false,
                    seenAgo: num(f["seenAgo"]),
                    lastCoordsTxAt: u32(f["lastCoordsTxAt"])
                )
            }
            let got = Radar3.stopTargets(now: try XCTUnwrap(u32(i["now"])), friends: friends).map(\.hexString)
            XCTAssertEqual(got, c["expected"] as? [String], c["id"] as? String ?? "?")
        }
    }

    func testReceiverTimelines() throws {
        for t in try XCTUnwrap(try vectors()["receiver"] as? [[String: Any]]) {
            let id = t["id"] as? String ?? "?"
            var entry: Radar3.ReceiverEntry?
            for step in try XCTUnwrap(t["steps"] as? [[String: Any]]) {
                let now = try XCTUnwrap(u32(step["now"]))
                if let rx = step["rx"] as? [String: Any] {
                    entry = Radar3.applyReceived(entry, try plaintext(rx), now: now)
                }
                let e = try XCTUnwrap(step["expected"] as? [String: Any])
                let fix = Radar3.cachedFix(entry, now: now)
                XCTAssertEqual(fix != nil, e["has_fix"] as? Bool, "\(id)@\(now)")
                XCTAssertEqual(Radar3.answersRequest(entry, now: now), e["answer_req"] as? Bool, "\(id)@\(now)")
                if let ef = e["fix"] as? [String: Any], let fix {
                    XCTAssertEqual(fix.latitude, try XCTUnwrap(num(ef["lat"])), accuracy: 1e-9, "\(id)@\(now)")
                    XCTAssertEqual(fix.longitude, try XCTUnwrap(num(ef["lon"])), accuracy: 1e-9, "\(id)@\(now)")
                    XCTAssertEqual(fix.accuracyMeters, try XCTUnwrap(num(ef["accuracy_m"])), accuracy: 1e-9, "\(id)@\(now)")
                    XCTAssertEqual(fix.rxAt, u32(ef["rx_at"]), "\(id)@\(now)")
                }
            }
        }
    }

    func testPlotVectorsThroughRadarDirectionMath() throws {
        let tolerance = 1e-6
        for c in try XCTUnwrap(try vectors()["plot"] as? [[String: Any]]) {
            let id = c["id"] as? String ?? "?"
            let i = try XCTUnwrap(c["input"] as? [String: Any])
            let e = try XCTUnwrap(c["expected"] as? [String: Any])
            let now = try XCTUnwrap(u32(i["now"]))
            let uwb = (i["uwb"] as? [String: Any]).map { (bearingDegrees: num($0["bearingDeg"]) ?? .nan, distanceMeters: num($0["distanceM"]) ?? .nan) }
            let own = (i["ownFix"] as? [String: Any]).map {
                Radar3.OwnPosition(
                    latitude: num($0["lat"]) ?? 0, longitude: num($0["lon"]) ?? 0,
                    accuracyMeters: num($0["accuracyM"]) ?? 0, ageSec: num($0["age"]) ?? 0
                )
            }
            let entry = (i["entry"] as? [String: Any]).map { en -> Radar3.ReceiverEntry in
                let f = en["fix"] as? [String: Any]
                return Radar3.ReceiverEntry(
                    fix: f.map {
                        Radar3.ReceivedFix(
                            latitude: num($0["lat"]) ?? 0, longitude: num($0["lon"]) ?? 0,
                            accuracyMeters: num($0["accuracyM"]) ?? 0, rxAt: u32($0["rxAt"]) ?? 0
                        )
                    },
                    reqUntil: u32(en["reqUntil"])
                )
            }
            let net = (i["netFix"] as? [String: Any]).map {
                Radar3.NetFix(
                    latitude: num($0["lat"]) ?? 0, longitude: num($0["lon"]) ?? 0, accuracyMeters: num($0["accuracyM"]) ?? 0,
                    createdAt: u32($0["createdAt"]) ?? 0, rxAt: u32($0["rxAt"])
                )
            }
            let selection = Radar3.selectSource(
                now: now, uwb: uwb, own: own, entry: entry, netFix: net, rssiDistanceMeters: num(i["rssiDistanceM"])
            )
            XCTAssertEqual(selection.kind.rawValue, e["source"] as? String, id)
            XCTAssertEqual(selection.ageSec, u32(e["ageSec"]), id)
            let plot = RadarDirectionMath.evaluate(source: selection.source, deviceHeadingDegrees: num(i["headingDeg"]) ?? 0)
            switch plot {
            case let .reliableBearing(absolute, relative, distance, _):
                XCTAssertEqual(e["kind"] as? String, "bearing", id)
                XCTAssertEqual(absolute, try XCTUnwrap(num(e["absolute"])), accuracy: tolerance, id)
                XCTAssertEqual(relative, try XCTUnwrap(num(e["relative"])), accuracy: tolerance, id)
                XCTAssertEqual(distance, try XCTUnwrap(num(e["distance"])), accuracy: tolerance, id)
                // r5: approximate GPS bearings carry an uncertainty wedge; precise GPS / UWB do not.
                let wedge = RadarDirectionMath.approximateUncertaintyDegrees(for: selection.source)
                if let precision = e["precision"] as? String {
                    XCTAssertEqual(wedge != nil, precision == "approximate", id)
                    if let wedge {
                        XCTAssertEqual(wedge, try XCTUnwrap(num(e["uncertaintyDeg"])), accuracy: tolerance, id)
                    }
                } else {
                    XCTAssertNil(wedge, id)
                }
            case let .distanceRingOnly(distance):
                XCTAssertEqual(e["kind"] as? String, "ring", id)
                XCTAssertEqual(distance, try XCTUnwrap(num(e["distance"])), accuracy: tolerance, id)
            }
        }
    }

    func testBleV13BearingVectorsStillMatch() throws {
        let vectors = try XCTUnwrap(try loadJSON("fixtures/ble-v1.3.json")["bearing_math_vectors"] as? [[String: Any]])
        for vec in vectors {
            let bearing = RadarDirectionMath.initialBearingDegrees(
                lat1: num(vec["from_lat"]) ?? 0, lon1: num(vec["from_lon"]) ?? 0,
                lat2: num(vec["to_lat"]) ?? 0, lon2: num(vec["to_lon"]) ?? 0
            )
            XCTAssertEqual(bearing, try XCTUnwrap(num(vec["bearing_deg"])), accuracy: 1e-4)
        }
    }

    // MARK: - Engine behaviour

    func testRoundTripStopAndKeylessRejection() throws {
        let keysA = DeviceKeyStore()
        let keysB = DeviceKeyStore()
        let a = LocationSharingEngine(ownId: idA, deviceKeys: keysA)
        let b = LocationSharingEngine(ownId: idB, deviceKeys: keysB)
        let now: UInt32 = 1_797_064_800

        let f1 = try XCTUnwrap(a.makeFrame(
            to: idB, peerXpk: keysB.x25519PublicKeyData, flags: LocPlaintext.flagReq,
            coords: (43.96585, 28.64305, 4.2), now: now
        ))
        XCTAssertEqual(try f1.encode().count, 82)
        XCTAssertEqual(f1.maxHops, 0)
        XCTAssertEqual(a.lastCoordsTxAt[idB], now)

        // Legacy / unknown friend without an authenticated xpk.
        XCTAssertEqual(b.handleIncomingLocFrame(f1, senderX25519PublicKey: nil, now: now + 1), .drop(.unauthorizedPeer))

        guard case let .accepted(_, p, entry) = b.handleIncomingLocFrame(
            f1, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 1
        ) else {
            return XCTFail("expected accept")
        }
        XCTAssertTrue(p.isRequest)
        XCTAssertEqual(entry.fix?.latitude ?? 0, 43.96585, accuracy: 1e-7)
        XCTAssertTrue(Radar3.answersRequest(b.entry(for: idA), now: now + 2))

        // Replay of the same frame is dropped.
        XCTAssertEqual(b.handleIncomingLocFrame(f1, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 2), .drop(.replaySeq))

        // FLAG_STOP erases at once.
        let stop = try XCTUnwrap(a.makeStopFrame(to: idB, peerXpk: keysB.x25519PublicKeyData, now: now + 3))
        XCTAssertNil(a.lastCoordsTxAt[idB])
        guard case .accepted = b.handleIncomingLocFrame(stop, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 3) else {
            return XCTFail("expected STOP accept")
        }
        XCTAssertNil(b.entry(for: idA))
        XCTAssertNil(Radar3.cachedFix(b.entry(for: idA), now: now + 3))
    }

    func testPersistedSequenceSurvivesRestart() throws {
        let seqA = FileManager.default.temporaryDirectory.appendingPathComponent("radar3-seq-a-\(UUID().uuidString).json")
        let seqB = FileManager.default.temporaryDirectory.appendingPathComponent("radar3-seq-b-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: seqA)
            try? FileManager.default.removeItem(at: seqB)
        }
        let keysA = DeviceKeyStore()
        let keysB = DeviceKeyStore()
        let now: UInt32 = 1_797_064_800

        let f1 = try XCTUnwrap(LocationSharingEngine(ownId: idA, deviceKeys: keysA, sequenceStorageURL: seqA)
            .makeFrame(to: idB, peerXpk: keysB.x25519PublicKeyData, flags: 0, coords: (43.9, 28.6, 5), now: now))
        guard case .accepted = LocationSharingEngine(ownId: idB, deviceKeys: keysB, sequenceStorageURL: seqB)
            .handleIncomingLocFrame(f1, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 1) else {
            return XCTFail("first frame")
        }
        // B restarted: replay dropped.
        let b2 = LocationSharingEngine(ownId: idB, deviceKeys: keysB, sequenceStorageURL: seqB)
        XCTAssertEqual(b2.handleIncomingLocFrame(f1, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 2), .drop(.replaySeq))
        // A restarted: seq continues, B accepts.
        let f2 = try XCTUnwrap(LocationSharingEngine(ownId: idA, deviceKeys: keysA, sequenceStorageURL: seqA)
            .makeFrame(to: idB, peerXpk: keysB.x25519PublicKeyData, flags: 0, coords: (43.9, 28.6, 5), now: now + 5))
        guard case .accepted = b2.handleIncomingLocFrame(f2, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 6) else {
            return XCTFail("post-restart frame")
        }
    }

    func testNoCoordinatesInEventLog() throws {
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("radar3-redaction-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }
        let keysA = DeviceKeyStore()
        let keysB = DeviceKeyStore()
        let logger = EventLogger(deviceId: idB, fileURL: logURL)
        let relayB = RelayEngine(ownId: idB, keyStore: try OrganizerKeyStore(), eventLogger: logger)
        let a = LocationSharingEngine(ownId: idA, deviceKeys: keysA)
        let b = LocationSharingEngine(ownId: idB, deviceKeys: keysB)
        let now: UInt32 = 1_797_064_800

        let frame = try XCTUnwrap(a.makeFrame(
            to: idB, peerXpk: keysB.x25519PublicKeyData, flags: 0, coords: (44.4268, 26.1025, 7.5), now: now
        ))
        let wire = try frame.encode()
        logger.logRxFrame(byteCount: wire.count, frame: frame, peerId: idA)
        let delivered = try XCTUnwrap(relayB.receive(rawFrame: wire, now: UInt64(now + 1), peerId: idA).deliveredFrame)
        guard case .accepted = b.handleIncomingLocFrame(delivered, senderX25519PublicKey: keysA.x25519PublicKeyData, now: now + 1) else {
            return XCTFail("expected accept")
        }
        logger.logRelayStats(["loc_tx": .int(1), "loc_rx": .int(1), "loc_drop": .int(0)])
        logger.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertFalse(text.isEmpty)
        for needle in ["44.42", "26.10", "444268", "261025"] {
            XCTAssertFalse(text.contains(needle), "LOG-v1 must not contain \(needle)")
        }
    }

    func testRelayEngineSupersedesQueuedOwnLoc() throws {
        let keysA = DeviceKeyStore()
        let keysB = DeviceKeyStore()
        let relay = RelayEngine(ownId: idA, keyStore: try OrganizerKeyStore())
        let a = LocationSharingEngine(ownId: idA, deviceKeys: keysA)
        let now: UInt32 = 1_797_064_800
        let f1 = try XCTUnwrap(a.makeFrame(to: idB, peerXpk: keysB.x25519PublicKeyData, flags: 0, coords: (43.9, 28.6, 5), now: now))
        relay.originate(f1, now: UInt64(now))
        let f2 = try XCTUnwrap(a.makeFrame(to: idB, peerXpk: keysB.x25519PublicKeyData, flags: 0, coords: (43.9, 28.6, 5), now: now + 5))
        XCTAssertEqual(relay.removeQueuedOwnLoc(to: idB), 1)
        relay.originate(f2, now: UInt64(now + 5))
        let eligible = relay.eligibleFrames(for: idB, now: UInt64(now + 5))
        XCTAssertEqual(eligible.map(\.msgId), [f2.msgId])
        // max_hops = 0: never offered to anyone but the destination.
        XCTAssertTrue(relay.eligibleFrames(for: Data(hexString: "c3c3c3c3c3c3c3c3")!, now: UInt64(now + 5)).isEmpty)
    }

    func testBackgroundLocationWindowGate() {
        let w = Radar3.backgroundLocationWindow
        XCTAssertTrue(w(true, true, [nil, 12]))
        XCTAssertTrue(w(true, true, [60]))
        XCTAssertFalse(w(true, true, [60.5]), "friend last seen > 60 s ago")
        XCTAssertFalse(w(true, true, [nil]), "no friend seen")
        XCTAssertFalse(w(true, true, []), "no keyed friend")
        XCTAssertFalse(w(false, true, [1]), "sharing OFF")
        XCTAssertFalse(w(true, false, [1]), "no Always grant")
    }

    func testFieldDiagnosticsSkipKeysAndHints() {
        XCTAssertEqual(Radar3.skipCounterKey("no_key"), "loc_skip_nokey")
        XCTAssertEqual(Radar3.skipCounterKey("no_fix"), "loc_skip_nofix")
        XCTAssertEqual(Radar3.skipCounterKey("sharing_off"), "loc_skip_toggle")
        XCTAssertEqual(Radar3.skipCounterKey("out_of_range"), "loc_skip_notnearby")
        XCTAssertEqual(Radar3.skipCounterKey("background"), "loc_skip_background")
        XCTAssertNil(Radar3.skipCounterKey("rate"))
        XCTAssertEqual(Radar3.radarHint(hasKey: false, hasPeerFix: false, plotReliable: false), .rePair)
        XCTAssertEqual(Radar3.radarHint(hasKey: true, hasPeerFix: true, plotReliable: false), .gpsImprecise)
        XCTAssertNil(Radar3.radarHint(hasKey: true, hasPeerFix: true, plotReliable: true))
        XCTAssertNil(Radar3.radarHint(hasKey: true, hasPeerFix: false, plotReliable: false))
        XCTAssertEqual(Radar3Wording.rePairHint, "Re-pair (scan the code again) to see the direction")
        XCTAssertEqual(Radar3Wording.gpsImpreciseHint, "GPS imprecise here")
    }

    func testR5GpsPrecisionVectors() throws {
        for c in try XCTUnwrap(try vectors()["gps_precision"] as? [[String: Any]]) {
            let i = try XCTUnwrap(c["input"] as? [String: Any])
            let got = RadarDirectionMath.gpsPrecision(
                selfAccuracyMeters: try XCTUnwrap(num(i["selfAcc"])),
                peerAccuracyMeters: try XCTUnwrap(num(i["peerAcc"])),
                distanceMeters: try XCTUnwrap(num(i["dist"]))
            )
            XCTAssertEqual(got.rawValue, c["expected"] as? String, "\(i)")
        }
    }
}
