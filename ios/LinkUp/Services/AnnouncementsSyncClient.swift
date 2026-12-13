import Foundation

/// ANNOUNCE-IOS (4a890f62): what `GET /device/v1/announcements` can do wrong. None of it is fatal — `AppState`
/// uses `try?`, so a timeout or a captive portal simply skips this minute and LinkUp stays offline-first.
enum AnnouncementsSyncError: Error, Equatable {
    /// No network, DNS/TLS failure, or the 10 s request timeout.
    case offline
    /// No install key to present: the bearer **is** the install pubkey (§5.0), so there is nothing to send.
    case noInstallKey
    /// 401/403: this install is not enrolled (`POST /device/v1/enroll`), or its key was refused.
    case unauthorized
    /// Any HTTP status the contract does not define (§5.3).
    case server(status: Int)
    /// Not an HTTP response, or a `200` body that does not decode.
    case badResponse
}

/// The device announcement transport (§5.3) against the LinkUp cloud backend: `GET /device/v1/announcements`
/// with `Authorization: Bearer <install pubkey hex>` and the `?since=` cursor.
///
/// Same privacy stance as `HeatmapSyncClient` and `NetLocClient`: ephemeral `URLSession` (no cookies, no cache,
/// no credentials). The only bytes that leave the phone are the bearer (the anonymous install key the platform's
/// device protocol defines as this install's identity, §3) and the `?since=`/`?zone=` numbers — never a name, a
/// `user_id`, a coordinate or a BLE address.
///
/// The downloaded frames are **not** trusted here: `AnnouncementsResponse.parse` only checks the envelope, and
/// `AnnouncementDTO.verifiedAnnouncement` runs the ordinary BLE decode + organizer signature check before
/// `AppState` feeds anything into the receive path.
final class AnnouncementsSyncClient: AnnouncementsSyncService {
    let baseURL: URL

    private let session: URLSession
    /// Re-read per request so a key created after init (first run, keychain reset) is still used.
    private let bearer: () -> String?

    /// - Parameter configuration: test seam, so a `URLProtocol` stub can answer instead of the network.
    init(
        baseURL: URL,
        bearer: @escaping () -> String?,
        configuration: URLSessionConfiguration? = nil
    ) {
        self.baseURL = baseURL
        self.bearer = bearer
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        // No waiting for connectivity: a phone in a crowd loses the network constantly and every round is
        // cheap to skip (§5.3 needs nothing back-ordered).
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    /// §5.3: the deployment's signed announcements newer than `since` for the zone the reader stands in.
    /// 404 (a deployment without the device surface) is "nothing to fetch", not an error.
    func fetchAnnouncements(since: UInt64?, zones: [Int]) async throws -> AnnouncementsResponse? {
        guard let token = bearer()?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isInstallKeyHex(token) else {
            throw AnnouncementsSyncError.noInstallKey
        }
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("device/v1/announcements"),
            resolvingAgainstBaseURL: false
        ) else { throw AnnouncementsSyncError.badResponse }
        let items = AnnouncementsQuery.items(since: since, zones: zones)
        if !items.isEmpty { components.queryItems = items }
        guard let url = components.url else { throw AnnouncementsSyncError.badResponse }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else { throw AnnouncementsSyncError.badResponse }
        switch http.statusCode {
        case 200:
            guard let parsed = AnnouncementsResponse.parse(data) else { throw AnnouncementsSyncError.badResponse }
            return parsed
        case 401, 403:
            // Not enrolled (yet), or the key was refused. Retried next minute, never an error the user sees.
            throw AnnouncementsSyncError.unauthorized
        case 404:
            return nil
        default:
            throw AnnouncementsSyncError.server(status: http.statusCode)
        }
    }

    /// The bearer is the raw 32-byte Ed25519 install key as 64 lowercase hex (§5.0: not base64, not uppercase,
    /// not 33 bytes with a prefix).
    static func isInstallKeyHex(_ token: String) -> Bool {
        guard token.count == BLEConstants.publicKeySize * 2 else { return false }
        return token.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
    }

    /// One request, no retries: offline, DNS, TLS and timeout all collapse into `.offline`.
    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch is URLError {
            throw AnnouncementsSyncError.offline
        } catch {
            throw AnnouncementsSyncError.badResponse
        }
    }
}
