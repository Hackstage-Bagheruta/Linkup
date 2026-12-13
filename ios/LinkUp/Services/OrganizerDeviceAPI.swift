import Foundation

// ORG-IOS (task f0ff4363): the `/device/v1` transport — the four RULED routes of docs/ops/ORGANIZER-PLATFORM.md v1.2
// (spec commit 4cdb2dc), bodies frozen by LOW-6 §6. v1.2 §6.3 is the status-vs-state ruling this file obeys: the
// device `status` is the LOW-6 lifecycle mirror, and a report leaves a phone's map only when the signed RESOLVE frame
// has been verified — see `AppState.refreshActiveReports`.
//
//   POST /device/v1/enroll                  {"install_pubkey":"<64 hex>","sig":"<128 hex>"}
//   POST /device/v1/frames                  {"frame":"<hex>"} -> {"accepted":true,"msg_id":"<16 hex>"}
//   GET  /device/v1/reports/active?since=   {server_time, reports[…], frames[…]}
//   GET  /device/v1/announcements?since=    {server_time, announcements[…]}
//
// Nothing else on `/device/v1` exists: there is no `/device/v1/heatmap` (§5.4) and no `POST /device/v1/reports`
// (§5.5 — the v0 note/photo/severity DTO is superseded; a report is a LOW-6 REPORT frame).
//
// This file adds no frame codec and no report model. Frames go out exactly as `IssueReportCodec` built them (the
// same bytes the BLE path broadcasts), and the `reports/active` / `announcements` payloads are replayed through the
// ordinary BLE receive path, so the server is a second *transport*, never a second decoder.
//
// Auth (§5.0/§3): the bearer token **is** the install's anonymous Ed25519 public key in lowercase hex — the same
// LOW-6 `AnonymousReportKey` the HEAT uplink already uses, so there is no new secret, no account and no token
// store. Enrolling once proves possession: Ed25519 (RFC 8032, pure, no prehash) over the 55-byte preimage
// "linkup-device-enroll-v1" || pubkey(32). The ASCII domain keeps the enroll signature from ever being replayable
// as a frame (LOW-6 signs header||payload with no domain) or as a HEAT uplink.

// MARK: - §5.0 enroll

public struct DeviceEnrollRequest: Codable, Equatable, Sendable {
    /// The install's anonymous Ed25519 public key, 64 lowercase hex — and the bearer token of every later call.
    public let installPubkey: String
    /// Ed25519 over `"linkup-device-enroll-v1" || pubkey(32)`, 128 lowercase hex.
    public let sig: String

    enum CodingKeys: String, CodingKey {
        case installPubkey = "install_pubkey"
        case sig
    }

    public init(installPubkey: String, sig: String) {
        self.installPubkey = installPubkey
        self.sig = sig
    }
}

public struct DeviceEnrollResponse: Codable, Equatable, Sendable {
    public let enrolled: Bool
    public let installPubkey: String?

    enum CodingKeys: String, CodingKey {
        case enrolled
        case installPubkey = "install_pubkey"
    }

    public init(enrolled: Bool, installPubkey: String? = nil) {
        self.enrolled = enrolled
        self.installPubkey = installPubkey
    }
}

// MARK: - §5.3 announcements

/// One item of `GET /device/v1/announcements?since=<unix>`.
///
/// Pinned shape (v1.2 §5.3): `{msg_id, kind, key_id, created_at, ttl_sec, frame_hex}`. Every field except
/// `frame_hex` is a convenience mirror of the frame's own bytes, so they are all optional here and only ever used for
/// checking the mirror: **the authoritative values are inside the signed frame**. Unknown keys are tolerated
/// (Codable ignores them), which is how a `priority` echoed by a future backend reaches the banner without a spec
/// edit — see `priorityLevel`.
public struct DeviceAnnouncementDTO: Codable, Equatable, Sendable {
    public let msgId: String?
    /// `alert` | `stage_update` — mirror of the frame's payload byte 1.
    public let kind: String?
    public let keyId: Int?
    public let createdAt: UInt32?
    public let ttlSec: UInt16?
    /// Hex of the exact signed BCAST 0x01/0x02 frame: verified against `org_keys.json` exactly like a BLE frame.
    public let frameHex: String
    /// **Not** part of the pinned §5.3 item shape. v1.2 §6.1 defines `priority` as desk-side ordering only ("it is
    /// not in the frame and cannot be pushed to phones"), so this is read defensively and never required.
    public let priority: Int?

    enum CodingKeys: String, CodingKey {
        case msgId = "msg_id"
        case kind
        case keyId = "key_id"
        case createdAt = "created_at"
        case ttlSec = "ttl_sec"
        case frameHex = "frame_hex"
        case priority
    }

    public init(
        frameHex: String,
        msgId: String? = nil,
        kind: String? = nil,
        keyId: Int? = nil,
        createdAt: UInt32? = nil,
        ttlSec: UInt16? = nil,
        priority: Int? = nil
    ) {
        self.frameHex = frameHex
        self.msgId = msgId
        self.kind = kind
        self.keyId = keyId
        self.createdAt = createdAt
        self.ttlSec = ttlSec
        self.priority = priority
    }

    /// The frame bytes, bounded to the BLE maximum: a hostile response cannot hand the decoder a frame no real
    /// broadcast could be. `nil` for bad hex or an impossible length.
    public var frameData: Data? {
        guard let data = Data(hexString: frameHex),
              !data.isEmpty,
              data.count <= LinkUpBLEManager.maxFrameBytes else { return nil }
        return data
    }

    /// A usable priority: only `0...2` is meaningful (v1.2 §6.1 range). Anything outside is ignored rather than
    /// clamped up, so a junk or hostile value cannot turn itself into a banner.
    public var priorityLevel: Int? {
        guard let priority, (0...2).contains(priority) else { return nil }
        return priority
    }

    /// Priority 2 asks for the in-app banner. Absent, out-of-range or 0/1 → no banner.
    public var isPriorityBanner: Bool { priorityLevel == 2 }
}

public struct DeviceAnnouncementsResponse: Codable, Equatable, Sendable {
    public let serverTime: UInt32
    public let announcements: [DeviceAnnouncementDTO]

    enum CodingKeys: String, CodingKey {
        case serverTime = "server_time"
        case announcements
    }

    public init(serverTime: UInt32, announcements: [DeviceAnnouncementDTO]) {
        self.serverTime = serverTime
        self.announcements = announcements
    }
}

// MARK: - Errors (§4 closed set)

public enum OrganizerDeviceError: Error, Equatable {
    /// No network, DNS/TLS failure, timeout: a skipped round, never user-visible.
    case offline
    /// `401 unauthorized`: the bearer (install pubkey hex) was refused.
    case unauthorized
    /// `429 rate_limited` — LOW-6 §4 limits, or an edge limit.
    case rateLimited
    /// `413 body_too_large`: the frame can never be accepted, so the entry must be dropped, not retried.
    case tooLarge
    /// `400 <LOW-6 decode reason>` / `400 frame_hex_invalid`: permanent for this frame.
    case rejected(code: String)
    /// `5xx internal` (or any other unexpected status): transient, retried with backoff.
    case server(status: Int)
    case badResponse

    /// Whether retrying the same bytes could ever succeed. `false` = drop the outbox entry now.
    public var isPermanent: Bool {
        switch self {
        case .tooLarge, .rejected: return true
        case .offline, .unauthorized, .rateLimited, .server, .badResponse: return false
        }
    }

    /// Stable label for the outbox's `last_error` (diagnostics only, never sent anywhere).
    public var label: String {
        switch self {
        case .offline: return "offline"
        case .unauthorized: return "unauthorized"
        case .rateLimited: return "rate_limited"
        case .tooLarge: return "body_too_large"
        case let .rejected(code): return "rejected:\(code)"
        case let .server(status): return "server:\(status)"
        case .badResponse: return "bad_response"
        }
    }
}

// MARK: - Transport seam (injectable for tests)

/// The four RULED routes, behind one protocol so `AppState` can be driven by a stub with no network.
public protocol OrganizerDeviceTransport: AnyObject {
    /// The install bearer every call carries: the anonymous pubkey, 64 lowercase hex.
    var installBearer: String { get }
    func enroll() async throws -> DeviceEnrollResponse
    func postFrame(_ frame: Data) async throws -> PostFrameResponse
    func fetchActiveReports(since: UInt32) async throws -> ActiveReportsResponse
    func fetchAnnouncements(since: UInt32) async throws -> DeviceAnnouncementsResponse
}

// MARK: - Client

public final class OrganizerDeviceClient: OrganizerDeviceTransport, ReportSyncService {
    /// §5.0 RULED preimage prefix (23 ASCII bytes) — the only place those bytes are defined on iOS.
    public static let enrollDomain = "linkup-device-enroll-v1"
    /// 23-byte domain + 32-byte pubkey.
    public static let enrollPreimageLength = enrollDomain.utf8.count + 32

    public let baseURL: URL
    /// Bearer token = the install's anonymous public key in lowercase hex (§3/§5.0).
    public let installBearer: String
    /// Signs the enroll preimage. Returns the raw 64-byte Ed25519 signature.
    private let sign: (Data) throws -> Data

    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// - Parameter installPublicKey: the LOW-6 `AnonymousReportKey` public key (32 raw bytes). Never leaves the
    ///   phone except as the bearer token and inside a signed frame.
    public init(
        baseURL: URL,
        installPublicKey: Data,
        sign: @escaping (Data) throws -> Data,
        configuration: URLSessionConfiguration? = nil
    ) {
        self.baseURL = baseURL
        self.installBearer = installPublicKey.hexString
        self.sign = sign
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // §4: two small JSON calls per minute; a phone in a crowd loses the network constantly, so every round is
        // cheap to skip.
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    /// §5.0 signed bytes: `"linkup-device-enroll-v1" || pubkey(32)`, 55 bytes, no timestamp and no nonce.
    public static func enrollPreimage(installPublicKey: Data) -> Data {
        var data = Data(enrollDomain.utf8)
        data.append(installPublicKey)
        return data
    }

    // MARK: - §5.0 enroll

    public func enroll() async throws -> DeviceEnrollResponse {
        guard let pubkey = Data(hexString: installBearer), pubkey.count == 32 else {
            throw OrganizerDeviceError.badResponse
        }
        let signature: Data
        do {
            signature = try sign(Self.enrollPreimage(installPublicKey: pubkey))
        } catch {
            throw OrganizerDeviceError.badResponse
        }
        var request = try makeRequest(path: "device/v1/enroll", method: "POST", authed: false)
        request.httpBody = try encoder.encode(
            DeviceEnrollRequest(installPubkey: installBearer, sig: signature.hexString)
        )
        let (data, response) = try await send(request)
        let http = try httpResponse(response)
        switch http.statusCode {
        case 200, 201:
            guard let decoded = try? decoder.decode(DeviceEnrollResponse.self, from: data) else {
                throw OrganizerDeviceError.badResponse
            }
            return decoded
        default:
            throw Self.error(status: http.statusCode, data: data)
        }
    }

    // MARK: - §5.1 frames

    /// Posts the exact signed frame hex. Idempotent by `msg_id`: re-posting an applied frame answers
    /// `{"accepted":true}` again, so the outbox may retry freely.
    public func postFrame(_ frame: Data) async throws -> PostFrameResponse {
        var request = try makeRequest(path: "device/v1/frames", method: "POST")
        request.httpBody = try encoder.encode(PostFrameRequest(frame: frame.hexString))
        let (data, response) = try await send(request)
        let http = try httpResponse(response)
        switch http.statusCode {
        case 200, 201, 204:
            guard !data.isEmpty else { return PostFrameResponse(accepted: true) }
            guard let decoded = try? decoder.decode(PostFrameResponse.self, from: data) else {
                throw OrganizerDeviceError.badResponse
            }
            return decoded
        default:
            throw Self.error(status: http.statusCode, data: data)
        }
    }

    // MARK: - §5.2 reports/active

    public func fetchActiveReports(since: UInt32) async throws -> ActiveReportsResponse {
        try await get(
            path: "device/v1/reports/active",
            query: since,
            as: ActiveReportsResponse.self
        )
    }

    /// `ReportSyncService` (§6 of LOW-6) uses the same route; kept so the frozen interface stays satisfiable.
    public func fetchActive(since: UInt32) async throws -> ActiveReportsResponse {
        try await fetchActiveReports(since: since)
    }

    // MARK: - §5.3 announcements

    public func fetchAnnouncements(since: UInt32) async throws -> DeviceAnnouncementsResponse {
        try await get(
            path: "device/v1/announcements",
            query: since,
            as: DeviceAnnouncementsResponse.self
        )
    }

    // MARK: - Internals

    private func get<T: Decodable>(path: String, query: UInt32, as type: T.Type) async throws -> T {
        var request = try makeRequest(path: path, method: "GET")
        guard let url = request.url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw OrganizerDeviceError.badResponse
        }
        components.queryItems = [URLQueryItem(name: "since", value: String(query))]
        guard let withQuery = components.url else { throw OrganizerDeviceError.badResponse }
        request.url = withQuery
        let (data, response) = try await send(request)
        let http = try httpResponse(response)
        guard http.statusCode == 200 else {
            throw Self.error(status: http.statusCode, data: data)
        }
        guard let decoded = try? decoder.decode(T.self, from: data) else {
            throw OrganizerDeviceError.badResponse
        }
        return decoded
    }

    private func makeRequest(path: String, method: String, authed: Bool = true) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // §4: responses are never cached (cache-control: no-store on the server).
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if authed {
            guard !installBearer.isEmpty else { throw OrganizerDeviceError.unauthorized }
            request.setValue("Bearer \(installBearer)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch is URLError {
            throw OrganizerDeviceError.offline
        } catch {
            throw OrganizerDeviceError.badResponse
        }
    }

    private func httpResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw OrganizerDeviceError.badResponse }
        return http
    }

    /// §4 closed error set: `400` carries a LOW-6 decode reason (or `frame_hex_invalid` / `unknown_field:<name>`),
    /// `401 unauthorized`, `429 rate_limited`, `413 body_too_large`, `5xx internal`.
    static func error(status: Int, data: Data) -> OrganizerDeviceError {
        struct Body: Decodable { let error: String? }
        let code = (try? JSONDecoder().decode(Body.self, from: data))?.error
        switch status {
        case 401: return .unauthorized
        case 403: return .unauthorized
        case 413: return .tooLarge
        case 429: return .rateLimited
        case 400...499: return .rejected(code: code ?? "http_\(status)")
        default: return .server(status: status)
        }
    }
}
