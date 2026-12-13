import Foundation

/// What the crowd server can do wrong. None of it is fatal: `AppState.runHeatmapSync` uses `try?`, so a timeout,
/// a captive portal or a 5xx simply skips this round (LinkUp stays offline-first, HEAT.md §1).
enum HeatmapSyncError: Error, Equatable {
    /// No network, DNS/TLS failure, or the 10 s request timeout.
    case offline
    /// Any HTTP status the contract does not define (§3.1, §6).
    case server(status: Int)
    /// Not an HTTP response, or a body that does not decode.
    case badResponse
}

/// HEAT-2 online transport (docs/spec/HEAT.md §3, §6): `POST /crowd` and `GET /heatmap` (plus the HEAT-GRID v2
/// `POST /grid` / `GET /grid?cell=`, docs/spec/HEAT-GRID.md §4) against the LinkUp cloud
/// backend. Shares the single host with NET-LOC (`CloudBackend.baseURLInfoKey`) and the same privacy stance as
/// `NetLocClient`: ephemeral `URLSession` (no cookies, no cache, no credentials), and only the six `CrowdUplink`
/// fields of §3.1 leave the phone — never a username, `user_id`, coordinate or BLE address (§7.2).
///
/// The downloaded snapshot is **not** trusted here: `AppState` runs it through the ordinary BLE `HEATMAP` decode
/// and signature check and only then queues it for relay (§6).
final class HeatmapSyncClient: HeatmapSyncService {
    let baseURL: URL

    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// - Parameter configuration: test seam, so a `URLProtocol` stub can answer instead of the network.
    init(baseURL: URL, configuration: URLSessionConfiguration? = nil) {
        self.baseURL = baseURL
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        // No waiting for connectivity: a phone in a crowd loses the network constantly, and every round is
        // cheap to skip (§2 tick is 2 s).
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    /// §3: one signed anonymous crowd report per zone window. 429 is the §3.3 per-install rate limit, not an error.
    func postCrowd(_ uplink: CrowdUplink) async throws -> CrowdUplinkResponse {
        var request = URLRequest(url: baseURL.appendingPathComponent("crowd"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(uplink)
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else { throw HeatmapSyncError.badResponse }
        switch http.statusCode {
        case 200, 201, 202, 204:
            return (try? decoder.decode(CrowdUplinkResponse.self, from: data)) ?? CrowdUplinkResponse(accepted: true)
        case 429:
            // The reference server answers `{"error":"rate_limited"}`; accept the §3.1 shape if it ever sends one.
            let reason = (try? decoder.decode(CrowdUplinkResponse.self, from: data))?.reason
            return CrowdUplinkResponse(accepted: false, reason: reason ?? "rate_limited")
        default:
            throw HeatmapSyncError.server(status: http.statusCode)
        }
    }

    /// §6: nil when the server has no snapshot yet (404), which is not an error.
    func fetchHeatmap() async throws -> HeatmapResponse? {
        var request = URLRequest(url: baseURL.appendingPathComponent("heatmap"))
        request.httpMethod = "GET"
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else { throw HeatmapSyncError.badResponse }
        switch http.statusCode {
        case 200:
            do { return try decoder.decode(HeatmapResponse.self, from: data) } catch { throw HeatmapSyncError.badResponse }
        case 404:
            return nil
        default:
            throw HeatmapSyncError.server(status: http.statusCode)
        }
    }

    /// HEAT-GRID §4.1: one signed anonymous crowd report per ~50 m cell, same response vocabulary as `/crowd`
    /// (204 accepted, 429 rate limited). A server without `HEAT_GRID=1` answers 404, which is not an error.
    func postGrid(_ uplink: GridUplink) async throws -> CrowdUplinkResponse {
        var request = URLRequest(url: baseURL.appendingPathComponent("grid"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(uplink)
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else { throw HeatmapSyncError.badResponse }
        switch http.statusCode {
        case 200, 201, 202, 204:
            return (try? decoder.decode(CrowdUplinkResponse.self, from: data)) ?? CrowdUplinkResponse(accepted: true)
        case 429:
            return CrowdUplinkResponse(accepted: false, reason: "rate_limited")
        case 404:
            return CrowdUplinkResponse(accepted: false, reason: "not_found")
        default:
            throw HeatmapSyncError.server(status: http.statusCode)
        }
    }

    /// HEAT-GRID §4.2: the signed region frame for `cellId`. 404 (`not_found` without `HEAT_GRID=1`, or
    /// `no_grid_data`) and a body that fails the v2 shape gate are "no grid", never an invented cell.
    func fetchGrid(cellId: Int64) async throws -> HeatGridResponse? {
        guard var components = URLComponents(url: baseURL.appendingPathComponent("grid"), resolvingAgainstBaseURL: false) else {
            throw HeatmapSyncError.badResponse
        }
        components.queryItems = [URLQueryItem(name: "cell", value: String(cellId))]
        guard let url = components.url else { throw HeatmapSyncError.badResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else { throw HeatmapSyncError.badResponse }
        switch http.statusCode {
        case 200:
            return HeatGridResponse.parse(data)
        case 404:
            return nil
        default:
            throw HeatmapSyncError.server(status: http.statusCode)
        }
    }

    /// One request, no retries: offline, DNS, TLS and timeout all collapse into `.offline`.
    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch is URLError {
            throw HeatmapSyncError.offline
        } catch {
            throw HeatmapSyncError.badResponse
        }
    }
}
