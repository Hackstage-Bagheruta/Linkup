import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

/// NET-LOC (docs/spec/RADAR-3.md §NET): replays core/netloc/traces/netloc_vectors.json and checks the
/// LocationSharingEngine NET path (shared seq counters with BLE, unchanged-mid skip, RAM-only netFix).
final class NetLocVectorTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // LinkUpTests
        .deletingLastPathComponent() // ios
        .deletingLastPathComponent() // repo root

    private func loadJSON(_ relative: String) throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent(relative))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func vectors() throws -> [String: Any] { try loadJSON("core/netloc/traces/netloc_vectors.json") }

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

    /// Keys for direction src → dst, as the writer (src) computes them.
    private func directionKeys(src: Data) throws -> (key: SymmetricKey, mailbox: SymmetricKey) {
        let k = try testKeys()
        let (mine, peer, dst) = src == idA ? (k.a, k.b, idB) : (k.b, k.a, idA)
        let peerPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer.x25519PublicKeyData)
        let (key, _) = try PairingCrypto.deriveLocKey(
            myPrivateKey: mine.x25519PrivateKey, peerPublicKey: peerPub, srcId: src, dstId: dst
        )
        let mbox = try NetLoc.mailboxKey(myPrivateKey: mine.x25519PrivateKey, peerPublicKey: peerPub, srcId: src, dstId: dst)
        return (key, mbox)
    }

    private struct BadBody: Error {}

    private func body(_ o: Any?) throws -> NetLoc.Body {
        guard case let .success(b) = NetLoc.parseBody(o) else { throw BadBody() }
        return b
    }

    // MARK: - Vectors

    func testMailboxVectors() throws {
        for c in try XCTUnwrap(try vectors()["mailboxes"] as? [[String: Any]]) {
            let src = try XCTUnwrap(Data(hexString: try XCTUnwrap(c["src_id"] as? String)))
            let mbox = try directionKeys(src: src).mailbox
            XCTAssertEqual(mbox.withUnsafeBytes { Data($0) }.hexString, c["mailbox_key_hex"] as? String)
            let unix = try XCTUnwrap(u32(c["unix"]))
            XCTAssertEqual(NetLoc.epochOf(unix), u32(c["epoch"]))
            XCTAssertEqual(NetLoc.mailboxId(mbox, epoch: NetLoc.epochOf(unix)), c["mailbox"] as? String)
        }
    }

    func testReaderEpochsAndPaths() throws {
        let v = try vectors()
        for c in try XCTUnwrap(v["reader_epochs"] as? [[String: Any]]) {
            let expected = try XCTUnwrap(c["expected"] as? [NSNumber]).map(\.uint32Value)
            XCTAssertEqual(NetLoc.readerEpochs(now: try XCTUnwrap(u32(c["now"]))), expected)
        }
        for c in try XCTUnwrap(v["paths"] as? [[String: Any]]) {
            let path = try XCTUnwrap(c["path"] as? String)
            XCTAssertEqual(NetLoc.isMailboxPath(path), c["valid"] as? Bool, path)
        }
    }

    func testPutVectorsSealByteExact() throws {
        for c in try XCTUnwrap(try vectors()["put"] as? [[String: Any]]) {
            let id = c["id"] as? String ?? "?"
            let src = try XCTUnwrap(Data(hexString: try XCTUnwrap(c["src_id"] as? String)))
            let dst = try XCTUnwrap(Data(hexString: try XCTUnwrap(c["dst_id"] as? String)))
            let f = try XCTUnwrap(c["fields"] as? [String: Any])
            let e = try XCTUnwrap(c["expected"] as? [String: Any])
            let eb = try body(e["body"])
            let k = try directionKeys(src: src)
            let p = LocPlaintext(
                latE7: Int32(try XCTUnwrap(num(f["latE7"]))),
                lonE7: Int32(try XCTUnwrap(num(f["lonE7"]))),
                accuracyDm: UInt16(try XCTUnwrap(num(f["accuracyDm"]))),
                seq: try XCTUnwrap(u32(f["seq"])),
                locFlags: UInt8(try XCTUnwrap(num(f["flags"])))
            )
            let put = try NetLoc.seal(
                key: k.key, mailboxKey: k.mailbox,
                mid: try XCTUnwrap(Data(hexString: eb.mid)), createdAt: eb.ts,
                srcId: src, dstId: dst, plaintext: p,
                nonce: try XCTUnwrap(NetLoc.unbase64url(eb.n))
            )
            XCTAssertEqual(put.path, e["path"] as? String, id)
            XCTAssertEqual(put.body, eb, id)
            // Canonical JSON parses back to the same body.
            XCTAssertEqual(NetLoc.parseBody(json: put.body.jsonData()), .success(eb), id)
        }
    }

    func testOpenVectors() throws {
        for c in try XCTUnwrap(try vectors()["open"] as? [[String: Any]]) {
            let id = c["id"] as? String ?? "?"
            let src = try XCTUnwrap(Data(hexString: try XCTUnwrap(c["src_id"] as? String)))
            let dst = try XCTUnwrap(Data(hexString: try XCTUnwrap(c["dst_id"] as? String)))
            let e = try XCTUnwrap(c["expected"] as? [String: Any])
            // The reader (dst) derives the same K_send for src → dst.
            let k = try testKeys()
            let (mine, peer) = dst == idB ? (k.b, k.a) : (k.a, k.b)
            let (key, _) = try PairingCrypto.deriveLocKey(
                myPrivateKey: mine.x25519PrivateKey,
                peerPublicKey: try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer.x25519PublicKeyData),
                srcId: src, dstId: dst
            )
            let result: Result<LocPlaintext, NetLocError>
            switch NetLoc.parseBody(c["body"]) {
            case let .failure(err): result = .failure(err)
            case let .success(b): result = NetLoc.open(key: key, body: b, srcId: src, dstId: dst, now: try XCTUnwrap(u32(c["now"])))
            }
            if e["ok"] as? Bool == true {
                guard case let .success(p) = result else { return XCTFail("\(id): \(result)") }
                let v = try XCTUnwrap(e["value"] as? [String: Any])
                XCTAssertEqual(Double(p.latE7), num(v["latE7"]), id)
                XCTAssertEqual(Double(p.lonE7), num(v["lonE7"]), id)
                XCTAssertEqual(Double(p.accuracyDm), num(v["accuracyDm"]), id)
                XCTAssertEqual(p.seq, u32(v["seq"]), id)
                XCTAssertEqual(Double(p.locFlags), num(v["flags"]), id)
            } else {
                guard case let .failure(err) = result else { return XCTFail("\(id) must fail") }
                XCTAssertEqual(err.code, e["error"] as? String, id)
            }
        }
    }

    func testDecisionVectors() throws {
        for c in try XCTUnwrap(try vectors()["decision"] as? [[String: Any]]) {
            let id = c["id"] as? String ?? "?"
            let i = try XCTUnwrap(c["input"] as? [String: Any])
            let e = try XCTUnwrap(c["expected"] as? [String: Any])
            let own = (i["ownFix"] as? [String: Any]).map {
                Radar3.OwnFixState(ageSec: num($0["age"]) ?? 0, accuracyMeters: num($0["accuracyM"]) ?? 0)
            }
            let d = NetLoc.netDecision(NetLoc.DecisionInput(
                now: try XCTUnwrap(u32(i["now"])),
                netEnabled: i["netEnabled"] as? Bool ?? false,
                online: i["online"] as? Bool ?? false,
                appForeground: i["appForeground"] as? Bool ?? false,
                friendHasKey: i["friendHasKey"] as? Bool ?? false,
                friendInBle: i["friendInBle"] as? Bool ?? false,
                sharingEnabled: i["sharingEnabled"] as? Bool ?? false,
                radarOpen: i["radarOpen"] as? Bool ?? false,
                netReqUntil: u32(i["netReqUntil"]),
                ownFix: own,
                lastPutAt: u32(i["lastPutAt"]),
                lastGetAt: u32(i["lastGetAt"])
            ))
            if let put = e["put"] as? [String: Any] {
                XCTAssertEqual(d.put.map { Double($0.flags) }, num(put["flags"]), id)
                XCTAssertEqual(d.put?.coords, put["coords"] as? Bool, id)
            } else {
                XCTAssertNil(d.put, id)
            }
            XCTAssertEqual(d.get, e["get"] as? Bool, id)
            XCTAssertEqual(d.reason, e["reason"] as? String, id)
        }
    }

    func testStopAndReceiverVectors() throws {
        let v = try vectors()
        for c in try XCTUnwrap(v["stop"] as? [[String: Any]]) {
            let i = try XCTUnwrap(c["input"] as? [String: Any])
            let friends = try XCTUnwrap(i["friends"] as? [[String: Any]]).map {
                NetLoc.StopCandidate(
                    id: Data(hexString: $0["id"] as? String ?? "") ?? Data(),
                    hasKey: $0["hasKey"] as? Bool ?? false,
                    lastCoordsPutAt: u32($0["lastCoordsPutAt"])
                )
            }
            let got = NetLoc.netStopTargets(now: try XCTUnwrap(u32(i["now"])), friends: friends).map(\.hexString)
            XCTAssertEqual(got, c["expected"] as? [String])
        }
        for t in try XCTUnwrap(v["receiver"] as? [[String: Any]]) {
            let id = t["id"] as? String ?? "?"
            var entry: NetLoc.Entry?
            for s in try XCTUnwrap(t["steps"] as? [[String: Any]]) {
                let now = try XCTUnwrap(u32(s["now"]))
                if let rx = s["rx"] as? [String: Any] {
                    let p = LocPlaintext(
                        latE7: Int32(num(rx["latE7"]) ?? 0), lonE7: Int32(num(rx["lonE7"]) ?? 0),
                        accuracyDm: UInt16(num(rx["accuracyDm"]) ?? 0), seq: u32(rx["seq"]) ?? 0,
                        locFlags: UInt8(num(rx["flags"]) ?? 0)
                    )
                    entry = NetLoc.applyNet(entry, p, createdAt: try XCTUnwrap(u32(s["created_at"])), now: now)
                }
                let e = try XCTUnwrap(s["expected"] as? [String: Any])
                XCTAssertEqual(entry?.netReqUntil.map { now < $0 } ?? false, e["answer_req"] as? Bool, "\(id)@\(now)")
                if let fix = e["net_fix"] as? [String: Any] {
                    let got = try XCTUnwrap(entry?.netFix)
                    XCTAssertEqual(got.latitude, try XCTUnwrap(num(fix["lat"])), accuracy: 1e-9)
                    XCTAssertEqual(got.longitude, try XCTUnwrap(num(fix["lon"])), accuracy: 1e-9)
                    XCTAssertEqual(got.accuracyMeters, try XCTUnwrap(num(fix["accuracyM"])), accuracy: 1e-9)
                    XCTAssertEqual(got.createdAt, u32(fix["createdAt"]))
                    XCTAssertEqual(got.rxAt, u32(fix["rxAt"]))
                } else {
                    XCTAssertNil(entry?.netFix, "\(id)@\(now)")
                }
            }
        }
    }

    // MARK: - Engine

    func testEngineRoundTripSharedSeqAndUnchangedMid() throws {
        let k = try testKeys()
        let a = LocationSharingEngine(ownId: idA, deviceKeys: k.a)
        let b = LocationSharingEngine(ownId: idB, deviceKeys: k.b)
        let now: UInt32 = 1_797_065_130
        let put = try XCTUnwrap(a.makeNetPut(
            to: idB, peerXpk: k.b.x25519PublicKeyData, flags: LocPlaintext.flagReq,
            coords: (43.96585, 28.64305, 4.8), now: now
        ))
        XCTAssertTrue(NetLoc.isMailboxPath(put.path))
        // The reader polls exactly the writer's mailbox.
        XCTAssertTrue(b.netReaderPaths(from: idA, peerXpk: k.a.x25519PublicKeyData, now: now + 5).contains(put.path))
        // The body never carries ids or coordinates in the clear.
        let json = String(decoding: put.body.jsonData(), as: UTF8.self)
        for needle in ["a1a1a1a1a1a1a1a1", "b2b2b2b2b2b2b2b2", "43.96", "28.64", "439658"] {
            XCTAssertFalse(json.contains(needle), needle)
        }

        guard case let .success(p) = b.handleNetBody(put.body, from: idA, senderXpk: k.a.x25519PublicKeyData, now: now + 5) else {
            return XCTFail("NET body must be accepted")
        }
        XCTAssertTrue(p.isRequest)
        let fix = try XCTUnwrap(b.netEntry(for: idA)?.netFix)
        XCTAssertEqual(fix.latitude, 43.9658500, accuracy: 1e-9)
        XCTAssertEqual(fix.rxAt, now + 5)
        // Polling the same blob again is skipped before opening (not a drop, no replay error).
        XCTAssertEqual(b.handleNetBody(put.body, from: idA, senderXpk: k.a.x25519PublicKeyData, now: now + 20), .failure(.unchangedMid))

        // Shared seq: a BLE frame built before the NET one (lower seq) is now a replay.
        let a2 = LocationSharingEngine(ownId: idA, deviceKeys: k.a)
        let ble = try XCTUnwrap(a2.makeFrame(to: idB, peerXpk: k.b.x25519PublicKeyData, flags: 0, coords: (43.9, 28.6, 5), now: now))
        XCTAssertEqual(b.handleIncomingLocFrame(ble, senderX25519PublicKey: k.a.x25519PublicKeyData, now: now + 6), .drop(.replaySeq))

        // NET FLAG_STOP erases the NET fix.
        let stop = try XCTUnwrap(a.makeNetStop(to: idB, peerXpk: k.b.x25519PublicKeyData, now: now + 30))
        guard case .success = b.handleNetBody(stop.body, from: idA, senderXpk: k.a.x25519PublicKeyData, now: now + 31) else {
            return XCTFail("NET stop must be accepted")
        }
        XCTAssertNil(b.netEntry(for: idA))
        XCTAssertNil(a.lastNetCoordsPutAt[idB])
    }

    /// UPLINK-IOS: the transport is opt-in, not compiled off. It still sends nothing by default: the user
    /// privacy switch (RADAR-3 §3) is OFF, and a build without a host is inert even after opting in.
    func testClientIsOptInAndOffByDefault() {
        let host = "https://cloud.invalid"
        XCTAssertFalse(NetLocClient(baseURLString: "").isEnabled)
        XCTAssertFalse(NetLocClient(baseURLString: host).isEnabled, "the privacy switch is off by default")
        XCTAssertFalse(NetLocClient(baseURLString: host, optedIn: false).isEnabled)
        XCTAssertFalse(NetLocClient(baseURLString: nil, optedIn: true, netLocationOptIn: true).isEnabled, "no host = inert")
        XCTAssertFalse(NetLocClient(baseURLString: host, optedIn: true).isEnabled,
                       "Friend location over internet is a separate switch, off by default")
        XCTAssertFalse(NetLocClient(baseURLString: host, optedIn: false, netLocationOptIn: true).isEnabled)
        XCTAssertTrue(NetLocClient(baseURLString: host, optedIn: true, netLocationOptIn: true).isEnabled)
        // Debug-only loopback over http, for the local reference server in `server/`.
        XCTAssertTrue(NetLocClient(baseURLString: "http://127.0.0.1:8787", optedIn: true, netLocationOptIn: true).isEnabled)
        XCTAssertEqual(NetLocClient.baseURLInfoKey, "LinkUpNetLocBaseURL")
        // The host lives in ios/project.yml (LINKUP_CLOUD_BASE_URL → this key), never in Swift; here we only
        // prove that the app bundle carries a usable value (see CloudBackendTests for the full resolution).
        let configured = Bundle(for: AppState.self).object(forInfoDictionaryKey: NetLocClient.baseURLInfoKey) as? String
        XCTAssertNotNil(CloudBackend.baseURL(infoValue: configured), "the build must configure a backend")
        XCTAssertEqual(CloudBackend.baseURL(infoValue: configured)?.scheme, "https")
    }

    func testEpochGraceTwoBlobsDoNotPingPong() throws {
        let k = try testKeys()
        let a = LocationSharingEngine(ownId: idA, deviceKeys: k.a)
        let b = LocationSharingEngine(ownId: idB, deviceKeys: k.b)
        let t0: UInt32 = 1_797_065_090 // 10 s before an epoch boundary
        let old = try XCTUnwrap(a.makeNetPut(to: idB, peerXpk: k.b.x25519PublicKeyData, flags: 0, coords: (43.9, 28.6, 5), now: t0))
        let new = try XCTUnwrap(a.makeNetPut(to: idB, peerXpk: k.b.x25519PublicKeyData, flags: 0, coords: (43.9, 28.6, 5), now: t0 + 15))
        XCTAssertNotEqual(old.path, new.path, "the two puts land in different epoch mailboxes")
        let xpk = k.a.x25519PublicKeyData
        guard case .success = b.handleNetBody(old.body, from: idA, senderXpk: xpk, now: t0 + 16),
              case .success = b.handleNetBody(new.body, from: idA, senderXpk: xpk, now: t0 + 16) else {
            return XCTFail("both bodies accepted once")
        }
        // Grace polling returns both blobs again, alternately: skipped, never re-opened (no replay drop).
        for t in [t0 + 31, t0 + 46] {
            XCTAssertEqual(b.handleNetBody(old.body, from: idA, senderXpk: xpk, now: t), .failure(.unchangedMid))
            XCTAssertEqual(b.handleNetBody(new.body, from: idA, senderXpk: xpk, now: t), .failure(.unchangedMid))
        }
    }
}
