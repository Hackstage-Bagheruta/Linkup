import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// ANNOUNCE-TRUST-FETCH: `GET /org/v1/keys` — the organizer's **public** Ed25519 key, over HTTPS.
///
/// This is the transport for trust rule R3 (Models/OrganizerKeyFetch.swift): a new key is only ever accepted over
/// HTTPS. The guard is enforced twice and both checks are pure functions, so they are unit-testable off-device:
///
///  1. `secureURL(base:)` refuses a base URL that is not `https` **before** a request is built, so on a plaintext
///     host no bytes leave the phone at all (not even a DNS lookup for this route);
///  2. `permitsRedirect(to:)` refuses to follow a redirect to a non-`https` URL, and the response's own URL is
///     re-checked afterwards, so a TLS host that bounces to `http://` cannot downgrade the answer.
///
/// Stricter than the rest of `CloudBackend` on purpose: that policy allows plaintext `http` to loopback in DEBUG
/// (for `server/`), which is fine for crowd counts and location blobs. A key is not data — it is trust — so the key
/// route takes no loopback exception. A developer who wants to exercise it locally uses the transport seam below
/// (which is also what the tests use) or a local TLS endpoint.
///
/// No auth header: public keys are public by design, and a **fresh install with no enrollment** must be able to
/// fetch the desk key — that is the whole point of this task. Nothing about the phone leaves the app except this
/// one GET.
enum OrganizerKeyFetchError: Error, Equatable {
    /// The configured base URL (or a redirect target, or the answering URL) is not HTTPS. R3: nothing admitted.
    case insecureTransport(String)
    /// No network, DNS failure, TLS failure, or the request timeout.
    case offline
    /// Any HTTP status the route does not define for success.
    case server(status: Int)
    /// Not an HTTP response, or a body that is not the announced `{ keys: [...] }` shape.
    case badResponse
}

/// The seam `AppState` holds, so a test (or a future cache) can answer without a socket.
protocol OrganizerKeysService: AnyObject {
    /// `GET /org/v1/keys`. Throws `OrganizerKeyFetchError`; an `{ keys: [] }` body is a success that admits nothing.
    func fetchKeys() async throws -> OrganizerKeysResponse
}

/// The HTTPS client for `GET /org/v1/keys`.
///
/// Same privacy stance as `AnnouncementsSyncClient`, `HeatmapSyncClient` and `NetLocClient`: ephemeral
/// `URLSession`, no cookies, no credentials, no URL cache (`reloadIgnoringLocalCacheData` — a stale cached key
/// answer would defeat R1's TTL and could replay a key the desk has since retired), and no waiting for
/// connectivity (a key round is cheap to skip and is retried on the next cadence).
final class OrganizerKeysClient: OrganizerKeysService {
    /// `(request) async throws -> (data, response)`. Injected by tests so the plaintext-refusal rule can be proven
    /// without a socket, and so the default `URLSession` never has to appear in a Linux test.
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)

    let baseURL: URL
    private let transport: Transport

    /// Production init: ephemeral `URLSession` whose delegate refuses any redirect off HTTPS (R3).
    ///
    /// The guard is a separate object rather than `self` because `URLSession` needs its delegate at creation time,
    /// which is before a convenience initializer may touch `self`.
    convenience init(baseURL: URL, configuration: URLSessionConfiguration? = nil) {
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = OrganizerKeyFetchSettings.requestTimeoutSec
        config.timeoutIntervalForResource = OrganizerKeyFetchSettings.resourceTimeoutSec
        // No waiting for connectivity: a key round is cheap to skip and the next cadence retries it. (`@available`
        // is not enough here — swift-corelibs-foundation exposes the property as get-only.)
        #if canImport(Darwin)
        config.waitsForConnectivity = false
        #endif
        // The session retains its delegate, so the guard lives exactly as long as the session.
        let redirectGuard = OrganizerKeyRedirectGuard()
        let session = URLSession(configuration: config, delegate: redirectGuard, delegateQueue: nil)
        self.init(baseURL: baseURL) { request in
            try await session.data(for: request)
        }
    }

    /// Test seam. `transport` is called only after the HTTPS guard has passed.
    init(baseURL: URL, transport: @escaping Transport) {
        self.baseURL = baseURL
        self.transport = transport
    }

    // MARK: - R3 guards (pure)

    /// The request URL for this build's organizer host, or nil when the host is not HTTPS (R3).
    ///
    /// Deliberately `https`-only with no loopback exception — see the type comment.
    static func secureURL(base: URL) -> URL? {
        guard base.scheme?.lowercased() == "https", let host = base.host, !host.isEmpty else { return nil }
        return base.appendingPathComponent(OrganizerKeyFetchSettings.path)
    }

    /// May this redirect be followed? Only `https` → `https` (R3). A `302` to plaintext is refused, not chased.
    static func permitsRedirect(to url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && (url.host?.isEmpty == false)
    }

    /// Turn one HTTP answer into a parsed response, or into the reason it is worthless.
    ///
    /// Pure, and therefore the whole of `fetchKeys`' decision-making is executable on Linux (swift-corelibs-foundation
    /// does not let a test synthesise an `HTTPURLResponse`, so the rules live here rather than inline).
    static func classify(status: Int, url: URL?, body: Data) throws -> OrganizerKeysResponse {
        // R3, defence in depth: if the transport followed a downgrade anyway, the 200 body is worthless because of
        // *how* it arrived. Checked before the status and before parsing, so nothing from a plaintext round is ever
        // admitted.
        if let url, !permitsRedirect(to: url) {
            throw OrganizerKeyFetchError.insecureTransport(url.absoluteString)
        }
        guard status == 200 else { throw OrganizerKeyFetchError.server(status: status) }
        guard let parsed = OrganizerKeysResponse.parse(body) else { throw OrganizerKeyFetchError.badResponse }
        return parsed
    }

    // MARK: - Fetch

    func fetchKeys() async throws -> OrganizerKeysResponse {
        guard let url = Self.secureURL(base: baseURL) else {
            throw OrganizerKeyFetchError.insecureTransport(baseURL.absoluteString)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // No Authorization: `/org/v1/keys` is public by design (the seed never leaves the desk), and a fresh
        // install with no enrollment has nothing to present (§5.0's bearer is the *device* route's rule).

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch {
            throw OrganizerKeyFetchError.offline
        }

        guard let http = response as? HTTPURLResponse else { throw OrganizerKeyFetchError.badResponse }
        return try Self.classify(status: http.statusCode, url: http.url, body: data)
    }

    // MARK: - URLSessionTaskDelegate (R3, defence in depth)

    /// R3: never follow a redirect off HTTPS. Returning nil cancels the redirect, so the task completes with the
    /// 3xx response, which `fetchKeys` rejects through the status check — nothing from that round is admitted.
    ///
    /// `@unchecked Sendable`: the type has no state at all; `URLSession` requires a delegate it can hand across
    /// queues.
    final class OrganizerKeyRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            if let target = request.url, OrganizerKeysClient.permitsRedirect(to: target) { return request }
            return nil
        }
    }
}

/// In-memory service for tests and for a build without an organizer host: records what was asked and answers a
/// preset body or error. Never touches the network.
final class MockOrganizerKeysService: OrganizerKeysService {
    var response: OrganizerKeysResponse?
    var error: Error?
    private(set) var fetchCount = 0

    init(response: OrganizerKeysResponse? = nil, error: Error? = nil) {
        self.response = response
        self.error = error
    }

    func fetchKeys() async throws -> OrganizerKeysResponse {
        fetchCount += 1
        if let error { throw error }
        guard let response else { throw OrganizerKeyFetchError.badResponse }
        return response
    }
}
