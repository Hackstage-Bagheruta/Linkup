import Foundation

// ORG-IOS (task f0ff4363, ruling 4bbac11d): the `/device/v1` transport for phones.
//
// LOW-6 §6 is authoritative and FRAME-based, so there is exactly one report model in the app: the LOW-6 frames
// this phone already builds and signs for BLE (`docs/spec/LOW-6.md`, `core/reports/report.mjs`). This file adds no
// report DTO of its own — it reuses `ReportSync.swift`'s frozen §6 interface:
//
//   POST /device/v1/frames {"frame":"<hex>"} -> {"accepted":true,"msg_id":"<hex>"}
//   GET  /device/v1/reports/active?since=<ts> -> {server_time, reports:[{report_id,category,lat,lon,
//                                                created_at,expires_at,yes,no,status}], frames:[...]}
//
// plus the announcements read (`GET /device/v1/announcements?since=<ts>`), whose frames are verified through the
// *unmodified* BLE BCAST path. No frame byte, category, threshold or TTL changes here; nothing here is on the BLE
// queue, so a slow or offline network can never delay BLE.
//
// Base URL: `CloudBackend` (one build setting, `LINKUP_CLOUD_BASE_URL` → CONTRACT v0's https://linkup.zuik.us.to,
// resolved identically for Debug and Release). No second host literal, no second resolver.

// MARK: - Announcements

/// One item of `GET /device/v1/announcements?since=<ts>`: the exact signed BCAST announcement frame, so the phone
/// verifies it with the same code as a frame that arrived over BLE.
public struct DeviceAnnouncementDTO: Codable, Equatable, Sendable {
    public let id: String
    public let expiresTs: UInt32
    public let frameB64: String
    /// Not one of CONTRACT v0's three keys: read tolerantly, absent = 0 (no banner). Desk `priority` is `0..2`;
    /// `2` raises the in-app banner.
    public let priority: Int?

    enum CodingKeys: String, CodingKey {
        case id, priority
        case expiresTs = "expires_ts"
        case frameB64 = "frame_b64"
    }

    public init(id: String, expiresTs: UInt32, frameB64: String, priority: Int? = nil) {
        self.id = id
        self.expiresTs = expiresTs
        self.frameB64 = frameB64
        self.priority = priority
    }

    /// `frame_b64` → frame bytes, bounded to the BLE maximum: a hostile response cannot hand the decoder
    /// something no real broadcast could be.
    public var frameData: Data? {
        guard let data = Data(base64Encoded: frameB64, options: []),
              !data.isEmpty,
              data.count <= LinkUpBLEManager.maxFrameBytes else { return nil }
        return data
    }

    public var isPriorityBanner: Bool { (priority ?? 0) >= 2 }
}

// MARK: - Errors

public enum OrganizerDeviceAPIError: Error, Equatable {
    /// No network, DNS/TLS failure or a timeout — a skipped round, never user-visible.
    case offline
    /// No device token yet (enroll needed / rejected it).
    case notEnrolled
    case unauthorized
    case rateLimited
    /// `{error: <machine_code>}` from a 4xx that is neither auth nor rate limit.
    case rejected(code: String)
    case server(status: Int)
    case badResponse
}

// MARK: - Client

/// Per-install device API: enrollment (`POST /device/v1/enroll`, CONTRACT v0), the LOW-6 §6 frame sync and the
/// announcements read. Ephemeral `URLSession` — no cookies, no cache, no credentials in a URL.
///
/// The device token is minted by `enroll` and then held here (`deviceToken`), because the frozen
/// `ReportSyncService` signatures do not carry it.
public protocol OrganizerDeviceEnrolling: AnyObject {
    func enroll(installPublicKey: Data, proof: Data) async throws -> String
    func fetchAnnouncements(since: UInt32, deviceToken: String) async throws -> [DeviceAnnouncementDTO]
}

/// Everything `AppState` needs from the device transport, in one injectable existential: enrollment, the LOW-6 §6
/// frame sync (unchanged signatures) and the announcements read. Tests inject a stub; the app injects
/// `OrganizerDeviceClient`.
public protocol OrganizerDeviceAPI: OrganizerDeviceEnrolling, ReportSyncService {}

public final class OrganizerDeviceClient: OrganizerDeviceAPI {
    /// Ed25519 preimage prefix of the enroll proof: `"linkup-device-enroll-v1" || install_pubkey(32)`.
    /// CONTRACT v0 fixes the enroll request as `{install_pubkey, proof}` but leaves the preimage bytes open; this is
    /// the app's proposal, reported to the human lead, and it is the only place those bytes are defined.
    public static let enrollProofPrefix = "linkup-device-enroll-v1"

    public let baseURL: URL

    /// Set by `AppState` right after a successful `enroll`; every authed call sends it as a bearer token.
    public var deviceToken: String?

    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(baseURL: URL, configuration: URLSessionConfiguration? = nil, deviceToken: String? = nil) {
        self.baseURL = baseURL
        self.deviceToken = deviceToken
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        // A phone in a crowd loses the network constantly; every round is cheap to skip.
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }

    /// The bytes the install key signs for `POST /device/v1/enroll`.
    public static func enrollProofMessage(installPublicKey: Data) -> Data {
        var data = Data(enrollProofPrefix.utf8)
        data.append(installPublicKey)
        return data
    }

    // MARK: Enrollment (CONTRACT v0)

    public func enroll(installPublicKey: Data, proof: Data) async throws -> String {
        struct Request: Encodable {
            let installPubkey: String
            let proof: String
            enum CodingKeys: String, CodingKey {
                case installPubkey = "install_pubkey"
                case proof
            }
        }
        struct Response: Decodable {
            let deviceToken: String
            enum CodingKeys: String, CodingKey { case deviceToken = "device_token" }
        }
        var request = URLRequest(url: baseURL.appendingPathComponent("device/v1/enroll"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(
            Request(installPubkey: installPublicKey.hexString, proof: proof.hexString)
        )
        let (data, response) = try await send(request)
        let http = try httpResponse(response)
        guard http.statusCode == 200 || http.statusCode == 201 else {
            throw Self.error(status: http.statusCode, data: data)
        }
        guard let decoded = try? decoder.decode(Response.self, from: data), !decoded.deviceToken.isEmpty else {
            throw OrganizerDeviceAPIError.badResponse
        }
        return decoded.deviceToken
    }

    // MARK: LOW-6 §6 frame sync (ReportSyncService — the frozen interface, unchanged)

    /// `POST /device/v1/frames` with the exact signed REPORT/VOTE frame hex. Idempotent server-side by `msg_id`.
    public func postFrame(_ frame: Data) async throws -> PostFrameResponse {
        var request = URLRequest(url: baseURL.appendingPathComponent("device/v1/frames"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try authorize(&request)
        request.httpBody = try encoder.encode(PostFrameRequest(frame: frame.hexString))
        let (data, response) = try await send(request)
        let http = try httpResponse(response)
        guard http.statusCode == 200 || http.statusCode == 201 || http.statusCode == 204 else {
            throw Self.error(status: http.statusCode, data: data)
        }
        // 204 = "already known": the idempotent resend, which is success for the outbox.
        guard !data.isEmpty else { return PostFrameResponse(accepted: true) }
        guard let decoded = try? decoder.decode(PostFrameResponse.self, from: data) else {
            throw OrganizerDeviceAPIError.badResponse
        }
        return decoded
    }

    /// `GET /device/v1/reports/active?since=<ts>`: the server's exact counts/status plus the signed frames this
    /// phone has not seen. Reuses the LOW-6 §6 DTO, so lat/lon stay 6 dp strings.
    public func fetchActive(since: UInt32) async throws -> ActiveReportsResponse {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("device/v1/reports/active"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [URLQueryItem(name: "since", value: String(since))]
        guard let url = components?.url else { throw OrganizerDeviceAPIError.badResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        try authorize(&request)
        let (data, response) = try await send(request)
        let http = try httpResponse(response)
        guard http.statusCode == 200 else {
            throw Self.error(status: http.statusCode, data: data)
        }
        guard let decoded = try? decoder.decode(ActiveReportsResponse.self, from: data) else {
            throw OrganizerDeviceAPIError.badResponse
        }
        return decoded
    }

    // MARK: Announcements

    public func fetchAnnouncements(since: UInt32, deviceToken: String) async throws -> [DeviceAnnouncementDTO] {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("device/v1/announcements"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [URLQueryItem(name: "since", value: String(since))]
        guard let url = components?.url else { throw OrganizerDeviceAPIError.badResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(deviceToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await send(request)
        let http = try httpResponse(response)
        guard http.statusCode == 200 else {
            throw Self.error(status: http.statusCode, data: data)
        }
        guard let items = try? decoder.decode([DeviceAnnouncementDTO].self, from: data) else {
            throw OrganizerDeviceAPIError.badResponse
        }
        return items
    }

    // MARK: - Internals

    private func authorize(_ request: inout URLRequest) throws {
        guard let deviceToken, !deviceToken.isEmpty else { throw OrganizerDeviceAPIError.notEnrolled }
        request.setValue("Bearer \(deviceToken)", forHTTPHeaderField: "Authorization")
    }

    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch is URLError {
            throw OrganizerDeviceAPIError.offline
        } catch {
            throw OrganizerDeviceAPIError.badResponse
        }
    }

    private func httpResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw OrganizerDeviceAPIError.badResponse }
        return http
    }

    static func error(status: Int, data: Data) -> OrganizerDeviceAPIError {
        switch status {
        case 401: return .unauthorized
        case 429: return .rateLimited
        case 500...599: return .server(status: status)
        case 400...499:
            struct Body: Decodable { let error: String? }
            let code = (try? JSONDecoder().decode(Body.self, from: data))?.error ?? "invalid_request"
            return .rejected(code: code)
        default: return .server(status: status)
        }
    }
}
