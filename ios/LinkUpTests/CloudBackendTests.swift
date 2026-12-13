import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

/// UPLINK-IOS: base-URL resolution, the opt-in gates and the offline/timeout behaviour of the two online
/// transports (NET-LOC, docs/spec/RADAR-3.md §NET; crowd heatmap, docs/spec/HEAT.md §3/§6).
///
/// No test here hard-codes the production host: `ios/project.yml` is the single source of it, and
/// `testBuildInfoPlistCarriesTheCloudHost` proves the app bundle received it. The clients are pointed at a
/// placeholder host (`.invalid`, RFC 6761) or at loopback, and the network is stubbed with `URLProtocol`.
final class CloudBackendTests: XCTestCase {
    /// RFC 6761 reserved TLD: never resolves, so a stray real request could not leave the machine either.
    private static let placeholderHost = "https://cloud.invalid"

    // MARK: - Base-URL resolution

    func testResolverAcceptsHttpsAndNormalisesToADirectoryURL() throws {
        XCTAssertEqual(
            CloudBackend.baseURL(infoValue: "https://cloud.invalid")?.absoluteString,
            "https://cloud.invalid/"
        )
        XCTAssertEqual(
            CloudBackend.baseURL(infoValue: "https://cloud.invalid/")?.absoluteString,
            "https://cloud.invalid/"
        )
        XCTAssertEqual(
            CloudBackend.baseURL(infoValue: "  https://cloud.invalid  ")?.absoluteString,
            "https://cloud.invalid/",
            "surrounding whitespace from an Info.plist value is trimmed"
        )
        XCTAssertEqual(
            CloudBackend.baseURL(infoValue: "https://cloud.invalid/api")?.absoluteString,
            "https://cloud.invalid/api/",
            "a base path is kept and made a directory"
        )
        // The path resolution the transports rely on (`URL(string: "/loc/…", relativeTo: base)`).
        let base = try XCTUnwrap(CloudBackend.baseURL(infoValue: "https://cloud.invalid"))
        XCTAssertEqual(URL(string: "/loc/0123", relativeTo: base)?.absoluteString, "https://cloud.invalid/loc/0123")
    }

    func testResolverRejectsEverythingThatIsNotAUselessHost() {
        for value in ["", "   ", "cloud.invalid", "not a url", "ftp://cloud.invalid", "https://", "https:///path"] {
            XCTAssertNil(CloudBackend.baseURL(infoValue: value), "must reject \(value.isEmpty ? "<empty>" : value)")
        }
        XCTAssertNil(CloudBackend.baseURL(infoValue: nil))
        // Plain http is Debug-only and loopback-only (local reference server in `server/`).
        XCTAssertNil(CloudBackend.baseURL(infoValue: "http://cloud.invalid", allowInsecureLoopback: true))
        XCTAssertNil(CloudBackend.baseURL(infoValue: "http://127.0.0.1:8787", allowInsecureLoopback: false))
        XCTAssertEqual(
            CloudBackend.baseURL(infoValue: "http://127.0.0.1:8787", allowInsecureLoopback: true)?.absoluteString,
            "http://127.0.0.1:8787/"
        )
        XCTAssertTrue(CloudBackend.isLoopback("localhost"))
        XCTAssertFalse(CloudBackend.isLoopback("cloud.invalid"))
    }

    /// The build setting must reach the app bundle in both configurations (`LINKUP_CLOUD_BASE_URL` lives in
    /// `settings.base`, which Debug and Release share; `LinkUpNetLocBaseURL` is its `$(…)` expansion).
    func testBuildInfoPlistCarriesTheCloudHost() throws {
        let bundle = Bundle(for: AppState.self)
        let raw = (bundle.object(forInfoDictionaryKey: CloudBackend.baseURLInfoKey) as? String) ?? ""
        XCTAssertFalse(raw.isEmpty, "ios/project.yml must set LINKUP_CLOUD_BASE_URL")
        XCTAssertFalse(raw.contains("$("), "the Info.plist value was not expanded from the build setting")
        let url = try XCTUnwrap(CloudBackend.baseURL(bundle: bundle), "base URL must resolve in the app bundle")
        XCTAssertEqual(url.scheme, "https", "the cloud backend is https-only")
        XCTAssertTrue(url.host?.contains(".") == true, "a real host, not a placeholder")
        XCTAssertEqual(CloudBackend.baseURLInfoKey, "LinkUpNetLocBaseURL")
        XCTAssertEqual(NetLocClient.baseURLInfoKey, CloudBackend.baseURLInfoKey, "one key for every feature")
    }

    // MARK: - Opt-in gates

    func testNetLocGateNeedsBothSwitchesAndAHost() throws {
        let base = try XCTUnwrap(CloudBackend.baseURL(infoValue: Self.placeholderHost))
        // netLocEnabled = shareLocationNearby && netLocationOptIn && baseURL != nil (Android parity, #7503).
        for share in [false, true] {
            for optIn in [false, true] {
                for url in [nil, base] as [URL?] {
                    XCTAssertEqual(
                        NetLoc.netLocEnabled(shareLocationNearby: share, netLocationOptIn: optIn, baseURL: url),
                        share && optIn && url != nil, "share=\(share) optIn=\(optIn) host=\(url != nil)"
                    )
                    XCTAssertEqual(
                        NetLoc.netLocEnabled(shareLocationNearby: share, netLocationOptIn: optIn, baseURL: url),
                        CloudBackend.netLocEnabled(shareLocationNearby: share, netLocationOptIn: optIn, baseURL: url),
                        "NetLoc must delegate to the single rule in CloudBackend"
                    )
                }
            }
        }
        XCTAssertFalse(NetLoc.netLocEnabled(shareLocationNearby: true, netLocationOptIn: false, baseURL: base),
                       "sharing ON alone is not consent to the internet upload")
    }

    func testCrowdSyncGateNeedsTheSwitchAndAServer() {
        XCTAssertFalse(HeatmapSyncSettings.isEnabled(shareCrowdData: false, isConfigured: true), "off by default")
        XCTAssertTrue(HeatmapSyncSettings.isEnabled(shareCrowdData: true, isConfigured: true))
        XCTAssertFalse(HeatmapSyncSettings.isEnabled(shareCrowdData: true, isConfigured: false), "no server")
        XCTAssertFalse(HeatmapSyncSettings.isEnabled(shareCrowdData: false, isConfigured: false))
    }

    // MARK: - NET-LOC transport gating

    func testNetLocClientIsInertUntilOptedIn() {
        StubURLProtocol.reset { _ in .success(.init(status: 204, body: Data())) }
        let client = NetLocClient(baseURLString: Self.placeholderHost, configuration: StubURLProtocol.configuration())
        XCTAssertFalse(client.isEnabled)
        XCTAssertFalse(client.isOptedIn)

        let put = expectation(description: "put completes as a failure")
        client.put(path: Self.mailboxPath, body: Self.body) { accepted in
            XCTAssertFalse(accepted)
            put.fulfill()
        }
        let get = expectation(description: "get completes with nil")
        client.get(path: Self.mailboxPath) { data in
            XCTAssertNil(data)
            get.fulfill()
        }
        wait(for: [put, get], timeout: 2)
        XCTAssertEqual(StubURLProtocol.requestCount, 0, "opted out = no request is even built")
    }

    func testNetLocClientSendsTheMailboxPathOnlyWhenOptedIn() {
        StubURLProtocol.reset { _ in .success(.init(status: 200, body: Data("{\"v\":1}".utf8))) }
        let client = NetLocClient(
            baseURLString: Self.placeholderHost,
            optedIn: true,
            netLocationOptIn: true,
            configuration: StubURLProtocol.configuration()
        )
        XCTAssertTrue(client.isEnabled)

        let get = expectation(description: "get")
        client.get(path: Self.mailboxPath) { data in
            XCTAssertEqual(data, Data("{\"v\":1}".utf8))
            get.fulfill()
        }
        wait(for: [get], timeout: 2)
        let request = StubURLProtocol.lastRequest
        XCTAssertEqual(request?.httpMethod, "GET")
        XCTAssertEqual(request?.url?.absoluteString, Self.placeholderHost + Self.mailboxPath)
        XCTAssertNil(request?.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request?.url?.query, "no coordinates, ids or tokens in the query")
    }

    func testAShortMailboxPathIsNeverSent() {
        StubURLProtocol.reset { _ in .success(.init(status: 204, body: Data())) }
        let client = NetLocClient(
            baseURLString: Self.placeholderHost,
            optedIn: true,
            netLocationOptIn: true,
            configuration: StubURLProtocol.configuration()
        )
        let done = expectation(description: "rejected locally")
        client.put(path: "/loc/nothex", body: Self.body) { accepted in
            XCTAssertFalse(accepted)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(StubURLProtocol.requestCount, 0, "§NET.2: the path must be 32 lowercase hex chars")
    }

    func testSetOptedInStopsTrafficImmediately() {
        StubURLProtocol.reset { _ in .success(.init(status: 200, body: Data())) }
        let client = NetLocClient(baseURLString: Self.placeholderHost, configuration: StubURLProtocol.configuration())
        client.setOptedIn(true)
        XCTAssertFalse(client.isEnabled, "sharing ON without the internet opt-in sends nothing")
        client.setNetLocationOptIn(true)
        XCTAssertTrue(client.isEnabled)
        XCTAssertTrue(client.isNetLocationOptedIn)
        client.setOptedIn(false)
        XCTAssertFalse(client.isEnabled)

        let done = expectation(description: "not sent")
        client.get(path: Self.mailboxPath) { data in
            XCTAssertNil(data)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(StubURLProtocol.requestCount, 0)
    }

    func testNetLocationOptInOffStopsTrafficImmediately() {
        StubURLProtocol.reset { _ in .success(.init(status: 200, body: Data())) }
        let client = NetLocClient(baseURLString: Self.placeholderHost, optedIn: true, netLocationOptIn: true,
                                  configuration: StubURLProtocol.configuration())
        XCTAssertTrue(client.isEnabled)
        client.setNetLocationOptIn(false)
        XCTAssertFalse(client.isEnabled)
        XCTAssertTrue(client.isOptedIn, "the radar sharing switch is untouched")

        let done = expectation(description: "not sent")
        client.get(path: Self.mailboxPath) { data in
            XCTAssertNil(data)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(StubURLProtocol.requestCount, 0)
        // Flipping back ON re-enables without a second NWPathMonitor start (it may only be started once).
        client.setNetLocationOptIn(true)
        XCTAssertTrue(client.isEnabled)
    }

    /// AppState: "Friend location over internet" is OFF on a fresh install, persists, and gates the transport
    /// together with "Share my position with friends nearby" (the build host is configured, see above).
    @MainActor
    func testAppStateNetLocationOptInIsSeparateDefaultOffAndPersisted() throws {
        let suite = "org.linkup.tests.netlocoptin.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let app = AppState(userDefaults: defaults)
        XCTAssertFalse(app.netLocationOptIn, "off by default")
        XCTAssertFalse(app.netLocTransportEnabled)
        app.shareLocationNearby = true
        XCTAssertFalse(app.netLocTransportEnabled, "radar sharing alone never enables the internet upload")
        app.netLocationOptIn = true
        XCTAssertTrue(app.netLocTransportEnabled)
        app.shareLocationNearby = false
        XCTAssertFalse(app.netLocTransportEnabled, "and it still needs radar sharing")
        app.shareLocationNearby = true
        app.netLocationOptIn = false
        XCTAssertFalse(app.netLocTransportEnabled)
        app.netLocationOptIn = true

        let relaunched = AppState(userDefaults: defaults)
        XCTAssertTrue(relaunched.netLocationOptIn, "the choice survives a relaunch")
        XCTAssertTrue(relaunched.netLocTransportEnabled)
    }

    // MARK: - Offline / timeout

    func testNetLocTimeoutAndOfflineAreGraceful() {
        for code in [URLError.timedOut, URLError.notConnectedToInternet, URLError.networkConnectionLost] {
            StubURLProtocol.reset { _ in .failure(URLError(code)) }
            let client = NetLocClient(
                baseURLString: Self.placeholderHost,
                optedIn: true,
                netLocationOptIn: true,
                configuration: StubURLProtocol.configuration()
            )
            let put = expectation(description: "put \(code.rawValue)")
            client.put(path: Self.mailboxPath, body: Self.body) { accepted in
                XCTAssertFalse(accepted, "a failed PUT is just a skipped round")
                put.fulfill()
            }
            let get = expectation(description: "get \(code.rawValue)")
            client.get(path: Self.mailboxPath) { data in
                XCTAssertNil(data)
                get.fulfill()
            }
            wait(for: [put, get], timeout: 2)
        }
    }

    func testHeatmapSyncOfflineAndTimeoutSurfaceAsOffline() async throws {
        for code in [URLError.timedOut, URLError.notConnectedToInternet, URLError.cannotFindHost] {
            StubURLProtocol.reset { _ in .failure(URLError(code)) }
            let client = try makeHeatmapClient()
            do {
                _ = try await client.fetchHeatmap()
                XCTFail("a \(code) must not look like a snapshot")
            } catch {
                XCTAssertEqual(error as? HeatmapSyncError, .offline)
            }
            do {
                _ = try await client.postCrowd(try Self.uplink())
                XCTFail("a \(code) must not look like an accepted uplink")
            } catch {
                XCTAssertEqual(error as? HeatmapSyncError, .offline)
            }
        }
    }

    // MARK: - Crowd transport wire contract (HEAT.md §3, §6)

    func testPostCrowdSendsExactlyTheSixContractFields() async throws {
        var captured: Data?
        StubURLProtocol.reset { request in
            captured = request.bodyData
            return .success(.init(status: 200, body: Data("{\"accepted\":true}".utf8)))
        }
        let client = try makeHeatmapClient()
        let uplink = try Self.uplink()
        let response = try await client.postCrowd(uplink)
        XCTAssertEqual(response, CrowdUplinkResponse(accepted: true))

        let request = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, Self.placeholderHost + "/crowd")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(captured)) as? [String: Any])
        XCTAssertEqual(
            Set(json.keys),
            ["zone_id", "level", "people_range_bucket", "window_end", "install_pubkey", "sig"],
            "§3.1: no username, user_id, coordinates or BLE address may ever be added"
        )
    }

    func testPostCrowdRateLimitIsNotAnError() async throws {
        StubURLProtocol.reset { _ in .success(.init(status: 429, body: Data("{\"error\":\"rate_limited\"}".utf8))) }
        let client = try makeHeatmapClient()
        let response = try await client.postCrowd(try Self.uplink())
        XCTAssertEqual(response, CrowdUplinkResponse(accepted: false, reason: "rate_limited"))
    }

    func testPostCrowdServerErrorIsTyped() async throws {
        StubURLProtocol.reset { _ in .success(.init(status: 500, body: Data())) }
        let client = try makeHeatmapClient()
        do {
            _ = try await client.postCrowd(try Self.uplink())
            XCTFail("a 500 is not an accepted uplink")
        } catch {
            XCTAssertEqual(error as? HeatmapSyncError, .server(status: 500))
        }
    }

    func testFetchHeatmapDecodesTheSnapshot() async throws {
        StubURLProtocol.reset { _ in .success(.init(status: 200, body: Self.heatmapJSON)) }
        let client = try makeHeatmapClient()
        let snapshot = try await client.fetchHeatmap()
        let response = try XCTUnwrap(snapshot)
        XCTAssertEqual(response.version, 1)
        XCTAssertEqual(response.snapshotAt, 1_797_100_000)
        XCTAssertEqual(response.ttlSec, 300)
        XCTAssertEqual(response.reemitSec, 90)
        XCTAssertEqual(response.zoneCount, 32)
        XCTAssertEqual(response.frameData, Data([0x00, 0x06, 0xAB, 0xCD]))
        let request = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, Self.placeholderHost + "/heatmap")
    }

    func testFetchHeatmapWithNoSnapshotYetIsNil() async throws {
        StubURLProtocol.reset { _ in .success(.init(status: 404, body: Data("{\"error\":\"not_found\"}".utf8))) }
        let client = try makeHeatmapClient()
        let response = try await client.fetchHeatmap()
        XCTAssertNil(response, "§6: no snapshot yet is not an error")
    }

    func testFetchHeatmapUndecodableBodyIsTyped() async throws {
        StubURLProtocol.reset { _ in .success(.init(status: 200, body: Data("{}".utf8))) }
        let client = try makeHeatmapClient()
        do {
            _ = try await client.fetchHeatmap()
            XCTFail("an empty body is not a snapshot")
        } catch {
            XCTAssertEqual(error as? HeatmapSyncError, .badResponse)
        }
    }

    // MARK: - Helpers

    private func makeHeatmapClient() throws -> HeatmapSyncClient {
        let base = try XCTUnwrap(CloudBackend.baseURL(infoValue: Self.placeholderHost))
        return HeatmapSyncClient(baseURL: base, configuration: StubURLProtocol.configuration())
    }

    private static let mailboxPath = "/loc/0123456789abcdef0123456789abcdef"

    private static var body: NetLoc.Body {
        NetLoc.Body(mid: "0011223344556677", ts: 1_797_000_000, n: "AAAA", c: "BBBB")
    }

    /// A real signed uplink (§3.2); the key is a test constant, never used by the app.
    private static func uplink() throws -> CrowdUplink {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x5A, count: 32))
        let plan = HeatmapUplinkRules.Plan(zoneId: 3, level: 2, peopleRangeBucket: 1, windowEnd: 1_797_100_000)
        return try CrowdUplink.signed(plan, key: key)
    }

    private static let heatmapJSON = Data("""
    {"version":1,"snapshot_at":1797100000,"ttl_sec":300,"reemit_sec":90,"zone_count":32,
     "frame_hex":"0006abcd","frame_b64":"AAb/zQ=="}
    """.utf8)
}

// MARK: - URLProtocol stub

/// Answers every request locally (or fails with a `URLError`) and records what reached the network layer, so a
/// test can prove that opting out sends **nothing** and that offline/timeout is handled without throwing.
final class StubURLProtocol: URLProtocol {
    struct Response {
        var status: Int
        var body: Data
    }

    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> Result<Response, URLError>)?
    private static var requests: [URLRequest] = []

    static func reset(handler: ((URLRequest) -> Result<Response, URLError>)?) {
        lock.lock()
        defer { lock.unlock() }
        self.handler = handler
        requests = []
    }

    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }

    static var lastRequest: URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return requests.last
    }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let handler = Self.handler
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        switch handler(request) {
        case let .success(response):
            guard let url = request.url,
                  let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: nil)
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            if !response.body.isEmpty { client?.urlProtocol(self, didLoad: response.body) }
            client?.urlProtocolDidFinishLoading(self)
        case let .failure(error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private extension URLRequest {
    /// `httpBody` is empty for a stubbed request, so read the stream `URLSession` hands to `URLProtocol`.
    var bodyData: Data? {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let size = 4_096
        var buffer = [UInt8](repeating: 0, count: size)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: size)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data.isEmpty ? nil : data
    }
}
