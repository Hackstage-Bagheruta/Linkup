import CoreLocation
import CryptoKit
import Foundation
import MapLibre
import XCTest
@testable import LinkUp

/// FIELD-HEATMAP (54de9dae): end-to-end verification of the iOS heatmap chain on `main`:
/// online phone (opt-in "Share crowd data") -> `POST /crowd` -> `GET /heatmap` (signed BCAST 0x06, 126 B)
/// -> verified against Debug `org_keys` (`key_id = 1`) -> BLE rebroadcast (hop 0 -> hop 1 -> hop 2, 90 s re-emit,
/// 300 s TTL) -> offline phone (Airplane Mode + BT, opt-in OFF, no sync client) verifies, updates map rows,
/// and renders `HeatmapStyle.features` + `HeatmapLegend`.
final class FieldHeatmapEndToEndTests: XCTestCase {
    // MARK: - Fixtures

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// RFC 8032 test vector 1 seed — matches `DEMO_SIGNING_SEED_HEX` in `server/heatmap/server.mjs`
    /// and Debug `OrganizerKeyStore.loadBundled()` (`key_id = 1`). Test/Debug only.
    private static let demoServerSeedHex = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"

    private func loadZones() throws -> HeatZonesDocument {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("fixtures/map/heat_zones.json"))
        return try XCTUnwrap(HeatZonesDocument.decode(data))
    }

    private func demoServerSigningKey() throws -> Curve25519.Signing.PrivateKey {
        let seed = try XCTUnwrap(Data(hexString: Self.demoServerSeedHex))
        return try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    }

    private func freshDefaults(_ tag: String) -> UserDefaults {
        let suite = "linkup.tests.fieldheatmap.\(tag).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @MainActor
    private func makeApp(
        tag: String,
        zones: HeatZonesDocument,
        sync: HeatmapSyncService?
    ) -> AppState {
        AppState(
            userDefaults: freshDefaults(tag),
            dedupStorageURL: nil,
            messageHistoryStorageURL: nil,
            anonymousReportKeyStore: InMemoryAnonymousReportKeyStore(seed: Data(repeating: 0x31, count: 32)),
            heatmapSyncService: sync,
            heatZones: zones
        )
    }

    private func makeHTTPResponseJSON(
        snapshotAt: UInt32,
        levels: [UInt8?],
        signingKey: Curve25519.Signing.PrivateKey
    ) throws -> (json: Data, rawFrame: Data) {
        let frame = try HeatmapCodec.makeFrame(
            keyId: 1,
            signingKey: signingKey,
            snapshotAt: snapshotAt,
            levels: levels,
            ttlSec: HeatConstants.ttlSec
        )
        let raw = try frame.encode()
        let payload: [String: Any] = [
            "version": Int(HeatConstants.payloadVersion),
            "snapshot_at": Int(snapshotAt),
            "ttl_sec": Int(HeatConstants.ttlSec),
            "reemit_sec": Int(HeatConstants.reemitSec),
            "zone_count": levels.count,
            "frame_hex": raw.hexString,
            "frame_b64": raw.base64EncodedString(),
        ]
        return (try JSONSerialization.data(withJSONObject: payload), raw)
    }

    // MARK: - 1. Online HTTP -> BLE hop 0/1/2 -> Offline Phone + Map Render

    @MainActor
    func testOnlineToBleToOfflineTwoHopChainAndMapRender() async throws {
        let zones = try loadZones()
        let signingKey = try demoServerSigningKey()
        let t0: UInt64 = 1_797_150_000

        var initialLevels = [UInt8?](repeating: nil, count: zones.zoneCount)
        initialLevels[0] = 4 // Main Stage: Packed
        initialLevels[1] = 2 // Garden Stage: Moderate
        let snapshot1 = try makeHTTPResponseJSON(snapshotAt: UInt32(t0), levels: initialLevels, signingKey: signingKey)
        XCTAssertEqual(snapshot1.rawFrame.count, 126, "HEAT-0 32-zone hop-0 BCAST frame is 126 bytes")

        let stubConfig = URLSessionConfiguration.ephemeral
        stubConfig.protocolClasses = [HeatServerStubProtocol.self]

        var postedUplinks: [CrowdUplink] = []
        var getCount = 0
        HeatServerStubProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            if request.httpMethod == "POST", url.path == "/crowd" {
                let body = request.httpBody ?? Self.readStream(request.httpBodyStream)
                let uplink = try JSONDecoder().decode(CrowdUplink.self, from: body)
                XCTAssertNil(MockHeatmapSyncService.verify(uplink, zoneCount: zones.zoneCount, nowSec: t0))
                postedUplinks.append(uplink)
                let resp = HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!
                return (resp, Data())
            }
            if request.httpMethod == "GET", url.path == "/heatmap" {
                getCount += 1
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (resp, snapshot1.json)
            }
            XCTFail("Unexpected request: \(request.httpMethod ?? "?") \(url.path)")
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { HeatServerStubProtocol.handler = nil }

        let client = HeatmapSyncClient(baseURL: URL(string: "http://127.0.0.1:8787/")!, configuration: stubConfig)

        // Phone A: online + opt-in "Share crowd data" ON.
        let phoneA = makeApp(tag: "onlineA", zones: zones, sync: client)
        phoneA.shareCrowdData = true
        // Directly verify POST /crowd through HeatmapSyncClient -> 204 accepted.
        let anonKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x55, count: 32))
        let plan = HeatmapUplinkRules.Plan(zoneId: 0, level: 4, peopleRangeBucket: 4, windowEnd: UInt32(t0))
        let postResult = try await client.postCrowd(try CrowdUplink.signed(plan, key: anonKey))
        XCTAssertEqual(postResult, CrowdUplinkResponse(accepted: true))
        XCTAssertEqual(postedUplinks.count, 1)

        // Phone A runs sync -> GET /heatmap -> verifies with Debug keyStore -> applies & queues hop-0 BLE frame.
        await phoneA.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0 + 5)))
        XCTAssertEqual(getCount, 1)
        XCTAssertEqual(phoneA.heatmapZoneLevels[0], HeatmapZoneLevel(id: 0, level: 4, source: .heatmap))
        XCTAssertEqual(phoneA.heatmapZoneLevels[1], HeatmapZoneLevel(id: 1, level: 2, source: .heatmap))
        XCTAssertEqual(phoneA.heatmapUpdatedAt, Date(timeIntervalSince1970: TimeInterval(t0)))

        // Phone B: offline (Airplane Mode + BT ON), opt-in OFF, no cloud client.
        let phoneB = makeApp(tag: "offlineB", zones: zones, sync: nil)
        XCTAssertFalse(phoneB.shareCrowdData)
        let eligibleForB = phoneA.relayEngine.eligibleFrames(for: phoneB.ownUserId, now: t0 + 5)
        let hop0Frame = try XCTUnwrap(eligibleForB.first { $0.broadcastPayload?.kind == .heatmap })
        XCTAssertEqual(hop0Frame.hopCount, 0)
        XCTAssertEqual(hop0Frame.ttlSec, HeatConstants.ttlSec)

        // BLE transfer A -> B
        let hop0Raw = try hop0Frame.encode()
        let outcomeB = phoneB.handleIncomingRawFrame(hop0Raw, fromPeerId: phoneA.ownUserId, now: UInt32(t0 + 6))
        guard case let .deliverAndRelay(_, relayedByB) = outcomeB else {
            return XCTFail("Expected offline Phone B to deliver and relay hop-1 frame, got \(outcomeB)")
        }
        XCTAssertEqual(relayedByB.hopCount, 1)
        XCTAssertEqual(relayedByB.hopTrace, [phoneB.ownUserId])
        XCTAssertEqual(phoneB.heatmapZoneLevels[0], HeatmapZoneLevel(id: 0, level: 4, source: .heatmap))
        XCTAssertEqual(phoneB.heatmapZoneLevels[1], HeatmapZoneLevel(id: 1, level: 2, source: .heatmap))
        XCTAssertNil(phoneB.heatmapZoneLevels[2].level)
        XCTAssertEqual(phoneB.heatmapUpdatedAt, Date(timeIntervalSince1970: TimeInterval(t0)))

        // Map UI render check on Offline Phone B: MLNPolygonFeature attributes & legend text.
        let features = HeatmapStyle.features(zones: zones.zones, levels: phoneB.heatmapZoneLevels)
        XCTAssertEqual(features.count, zones.zoneCount)
        XCTAssertEqual(features[0].attributes[HeatmapStyle.levelAttribute] as? NSNumber, 4)
        XCTAssertEqual(features[1].attributes[HeatmapStyle.levelAttribute] as? NSNumber, 2)
        XCTAssertEqual(features[2].attributes[HeatmapStyle.levelAttribute] as? NSNumber, -1)
        XCTAssertEqual(
            HeatmapStyle.updatedText(phoneB.heatmapUpdatedAt, now: Date(timeIntervalSince1970: TimeInterval(t0 + 10))),
            "Updated just now"
        )

        // Phone C: 2nd offline hop (receives hop-1 from B, delivers and relays hop-2).
        let phoneC = makeApp(tag: "offlineC", zones: zones, sync: nil)
        let eligibleForC = phoneB.relayEngine.eligibleFrames(for: phoneC.ownUserId, now: t0 + 7)
        let hop1Frame = try XCTUnwrap(eligibleForC.first { $0.broadcastPayload?.kind == .heatmap })
        XCTAssertEqual(hop1Frame.hopCount, 1)
        let outcomeC = phoneC.handleIncomingRawFrame(try hop1Frame.encode(), fromPeerId: phoneB.ownUserId, now: UInt32(t0 + 7))
        guard case let .deliverAndRelay(_, relayedByC) = outcomeC else {
            return XCTFail("Expected offline Phone C to deliver and relay hop-2 frame, got \(outcomeC)")
        }
        XCTAssertEqual(relayedByC.hopCount, 2)
        XCTAssertEqual(relayedByC.hopTrace, [phoneB.ownUserId, phoneC.ownUserId])
        XCTAssertEqual(phoneC.heatmapZoneLevels[0].level, 4)

        // Phone D: 3rd offline hop (receives hop-2 == maxHops, delivers ONLY, does not relay further).
        let phoneD = makeApp(tag: "offlineD", zones: zones, sync: nil)
        let outcomeD = phoneD.handleIncomingRawFrame(try relayedByC.encode(), fromPeerId: phoneC.ownUserId, now: UInt32(t0 + 8))
        guard case .deliver = outcomeD else {
            return XCTFail("Expected hop-2 frame to deliver without relaying further, got \(outcomeD)")
        }
        XCTAssertEqual(phoneD.heatmapZoneLevels[0].level, 4)
    }

    // MARK: - 2. Re-emit (90 s) & TTL (300 s) Expiry

    @MainActor
    func testReemit90sUpdatesOfflinePhoneAndTtl300sExpires() async throws {
        let zones = try loadZones()
        let signingKey = try demoServerSigningKey()
        let t0: UInt64 = 1_797_150_000

        var levels1 = [UInt8?](repeating: nil, count: zones.zoneCount)
        levels1[0] = 4
        let snap1 = try makeHTTPResponseJSON(snapshotAt: UInt32(t0), levels: levels1, signingKey: signingKey)

        var levels2 = [UInt8?](repeating: nil, count: zones.zoneCount)
        levels2[0] = 1
        let snap2 = try makeHTTPResponseJSON(snapshotAt: UInt32(t0 + 90), levels: levels2, signingKey: signingKey)

        let mock = MockHeatmapSyncService(zoneCount: zones.zoneCount, now: { t0 })
        mock.heatmapResponse = try JSONDecoder().decode(HeatmapResponse.self, from: snap1.json)

        let phoneA = makeApp(tag: "reemitA", zones: zones, sync: mock)
        phoneA.shareCrowdData = true
        let phoneB = makeApp(tag: "reemitB", zones: zones, sync: nil)

        // Round 1 (t0)
        await phoneA.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0)))
        let raw1 = try XCTUnwrap(phoneA.relayEngine.eligibleFrames(for: phoneB.ownUserId, now: t0).first {
            $0.broadcastPayload?.kind == .heatmap
        }).encode()
        phoneB.handleIncomingRawFrame(raw1, fromPeerId: phoneA.ownUserId, now: UInt32(t0 + 1))
        XCTAssertEqual(phoneB.heatmapZoneLevels[0].level, 4)

        // Before 90 s re-emit: no new GET.
        await phoneA.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0 + 89)))
        XCTAssertEqual(mock.fetchCount, 1)

        // At t0 + 90 s: server emits newer snapshot (zone 0 -> level 1), A fetches & rebroadcasts to B.
        mock.heatmapResponse = try JSONDecoder().decode(HeatmapResponse.self, from: snap2.json)
        await phoneA.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0 + 90)))
        XCTAssertEqual(mock.fetchCount, 2)

        let eligible2 = phoneA.relayEngine.eligibleFrames(for: phoneB.ownUserId, now: t0 + 90)
        let frame2 = try XCTUnwrap(eligible2.first { $0.createdAt == UInt32(t0 + 90) })
        phoneB.handleIncomingRawFrame(try frame2.encode(), fromPeerId: phoneA.ownUserId, now: UInt32(t0 + 91))
        XCTAssertEqual(phoneB.heatmapZoneLevels[0], HeatmapZoneLevel(id: 0, level: 1, source: .heatmap))
        XCTAssertEqual(phoneB.heatmapUpdatedAt, Date(timeIntervalSince1970: TimeInterval(t0 + 90)))

        // Past TTL (300 s after snapshot_at = t0 + 90): expired -> level nil & map feature attribute -1.
        phoneB.refreshHeatmap(now: Date(timeIntervalSince1970: TimeInterval(t0 + 90 + 301)))
        XCTAssertEqual(phoneB.heatmapZoneLevels[0], HeatmapZoneLevel(id: 0, level: nil, source: .expired))
        let expiredFeatures = HeatmapStyle.features(zones: zones.zones, levels: phoneB.heatmapZoneLevels)
        XCTAssertEqual(expiredFeatures[0].attributes[HeatmapStyle.levelAttribute] as? NSNumber, -1)
    }

    // MARK: - 3. AUDIT-1 Release Empty org_keys.json Behavior

    func testReleaseEmptyOrgKeyStoreDropsSignedHeatmapFrame() throws {
        let zones = try loadZones()
        let signingKey = try demoServerSigningKey()
        let t0: UInt64 = 1_797_150_000
        var levels = [UInt8?](repeating: nil, count: zones.zoneCount)
        levels[0] = 3
        let raw = try HeatmapCodec.makeFrame(keyId: 1, signingKey: signingKey, snapshotAt: UInt32(t0), levels: levels).encode()

        // Mirrors Release bundle (`ios/LinkUp/Resources/org_keys.json` == `[]`): no key_id 1 -> dropped.
        let emptyStore = try OrganizerKeyStore(keys: [])
        let relay = RelayEngine(ownId: Data(repeating: 0x0B, count: 8), keyStore: emptyStore)
        XCTAssertEqual(relay.receive(rawFrame: raw, now: UInt32(t0 + 1)), .drop(.unknownKey))

        var clientStore = HeatmapClientStore()
        XCTAssertEqual(clientStore.apply(rawFrame: raw, keyStore: emptyStore, nowSec: t0 + 1), .rejected(.unknownKeyId))
    }

    // MARK: - 4. Optional Live Local server/heatmap/server.mjs Harness

    /// Driven by `server/heatmap/verify_ios_e2e.sh` with `TEST_RUNNER_LINKUP_HEAT_TEST_URL=http://127.0.0.1:<port>`.
    /// Talks over real localhost TCP to a running `node server/heatmap/server.mjs` process.
    @MainActor
    func testLiveLocalServerEndToEndChainIfConfigured() async throws {
        guard let rawURL = ProcessInfo.processInfo.environment["LINKUP_HEAT_TEST_URL"],
              let baseURL = CloudBackend.baseURL(infoValue: rawURL) else {
            throw XCTSkip("Set LINKUP_HEAT_TEST_URL (via server/heatmap/verify_ios_e2e.sh) to run against live local server.mjs")
        }

        let zones = try loadZones()
        let now = Date()
        let nowSec = UInt64(now.timeIntervalSince1970)
        let client = HeatmapSyncClient(baseURL: baseURL)

        // 1. Real POST /crowd with anonymous Ed25519 signature -> server.mjs returns 204.
        let anonKey = Curve25519.Signing.PrivateKey()
        let plan = HeatmapUplinkRules.Plan(zoneId: 0, level: 3, peopleRangeBucket: 3, windowEnd: UInt32(nowSec))
        let postResp = try await client.postCrowd(try CrowdUplink.signed(plan, key: anonKey))
        XCTAssertEqual(postResp, CrowdUplinkResponse(accepted: true))

        // 2. Online Phone A calls real GET /heatmap -> verifies with Debug key_id 1 -> queues hop-0 BLE frame.
        let phoneA = makeApp(tag: "liveA", zones: zones, sync: client)
        phoneA.shareCrowdData = true
        await phoneA.runHeatmapSync(now: now)
        XCTAssertNotNil(phoneA.heatmapUpdatedAt, "Online phone must decode and apply live server.mjs snapshot")

        // 3. Offline Phone B (no network, opt-in OFF) receives BLE hop-0 frame, verifies, renders, and relays hop-1.
        let phoneB = makeApp(tag: "liveB", zones: zones, sync: nil)
        let eligible = phoneA.relayEngine.eligibleFrames(for: phoneB.ownUserId, now: nowSec)
        let frame = try XCTUnwrap(eligible.first { $0.broadcastPayload?.kind == .heatmap })
        let raw = try frame.encode()
        XCTAssertEqual(raw.count, 126)

        let outcome = phoneB.handleIncomingRawFrame(raw, fromPeerId: phoneA.ownUserId, now: UInt32(nowSec))
        guard case let .deliverAndRelay(_, relayed) = outcome else {
            return XCTFail("Expected live server frame to deliver and relay on offline phone, got \(outcome)")
        }
        XCTAssertEqual(relayed.hopCount, 1)
        // verify_ios_e2e.sh seeds zone 0 via 3 distinct /24 reporters (level 3) before launching XCTest.
        XCTAssertEqual(phoneB.heatmapZoneLevels[0].level, 3)
        let features = HeatmapStyle.features(zones: zones.zones, levels: phoneB.heatmapZoneLevels)
        XCTAssertEqual(features[0].attributes[HeatmapStyle.levelAttribute] as? NSNumber, 3)
    }

    // MARK: - Helpers

    private static func readStream(_ stream: InputStream?) -> Data {
        guard let stream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class HeatServerStubProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
