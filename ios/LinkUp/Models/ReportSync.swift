import Foundation

// LOW-6 §6 (1837bea6): server sync. The DTOs below are the FROZEN contract (ORGANIZER-PLATFORM §5.1/§5.2 rules
// them; ruling [task:4bbac11d]) and must not be re-shaped. JSON field names = the vectors' `server` section.

public enum ReportSyncSettings {
    /// Why the online mirror may be used at all, decided per round and never at compile time: the user's opt-in
    /// **and** a host in this build. OFF = LOW-6 stays BLE-only, exactly as it shipped.
    public static func isEnabled(shareIssueReportsOnline: Bool, isConfigured: Bool) -> Bool {
        shareIssueReportsOnline && isConfigured
    }
}

public struct PostFrameRequest: Codable, Equatable, Sendable {
    /// Hex of the signed BCAST frame (REPORT, VOTE or RESOLVE).
    public let frame: String

    public init(frame: String) { self.frame = frame }
}

public struct PostFrameResponse: Codable, Equatable, Sendable {
    public let accepted: Bool
    public let msgId: String?
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case accepted
        case msgId = "msg_id"
        case reason
    }

    public init(accepted: Bool, msgId: String? = nil, reason: String? = nil) {
        self.accepted = accepted
        self.msgId = msgId
        self.reason = reason
    }
}

public struct ActiveReportDTO: Codable, Equatable, Sendable {
    public let reportId: String
    public let category: Int
    /// 6 dp strings, as in MEET-1.
    public let lat: String
    public let lon: String
    public let createdAt: UInt32
    public let expiresAt: UInt32
    /// Exact counts (shown without "~").
    public let yes: Int
    public let no: Int
    public let status: String

    enum CodingKeys: String, CodingKey {
        case reportId = "report_id"
        case category, lat, lon
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case yes, no, status
    }
}

public struct ActiveReportsResponse: Codable, Equatable, Sendable {
    public let serverTime: UInt32
    public let reports: [ActiveReportDTO]
    /// Signed frames the server holds; clients treat each one as if received over BLE (and relay it).
    public let frames: [String]

    enum CodingKeys: String, CodingKey {
        case serverTime = "server_time"
        case reports, frames
    }
}

/// `POST /v1/frames` and `GET /v1/reports/active?since=` (LOW-6 §6).
public protocol ReportSyncService: AnyObject {
    func postFrame(_ frame: Data) async throws -> PostFrameResponse
    func fetchActive(since: UInt32) async throws -> ActiveReportsResponse
}

/// In-memory server for tests: verifies frames exactly as §2.3/§2.4 and applies the §4 rules (exact counts).
public final class MockReportSyncService: ReportSyncService {
    private let keyStore: OrganizerKeyStore
    private let now: () -> UInt32
    private var store = IssueReportStore()
    private var frames: [(createdAt: UInt32, hex: String)] = []
    private var heldIds: Set<Data> = []

    public init(keyStore: OrganizerKeyStore, now: @escaping () -> UInt32 = { UInt32(Date().timeIntervalSince1970) }) {
        self.keyStore = keyStore
        self.now = now
    }

    public func postFrame(_ frame: Data) async throws -> PostFrameResponse {
        switch IssueReportCodec.decode(rawFrame: frame, keyStore: keyStore) {
        case let .failure(error):
            return PostFrameResponse(accepted: false, reason: error.rawValue)
        case let .success(event):
            if heldIds.insert(event.msgId).inserted {
                store.apply(event)
                frames.append((event.createdAt, frame.hexString))
            }
            return PostFrameResponse(accepted: true, msgId: event.msgId.hexString)
        }
    }

    public func fetchActive(since: UInt32) async throws -> ActiveReportsResponse {
        let t = now()
        let reports = store.reports.values
            .sorted { ($0.createdAt, $0.id.hexString) < ($1.createdAt, $1.id.hexString) }
            .compactMap { report -> ActiveReportDTO? in
                guard let state = store.state(id: report.id, now: t), state.status.isVisible else { return nil }
                return ActiveReportDTO(
                    reportId: report.id.hexString,
                    category: Int(report.category),
                    lat: Self.sixDecimals(report.latE6),
                    lon: Self.sixDecimals(report.lonE6),
                    createdAt: report.createdAt,
                    expiresAt: report.expiresAt,
                    yes: state.yes,
                    no: state.no,
                    status: state.status.rawValue
                )
            }
        return ActiveReportsResponse(
            serverTime: t,
            reports: reports,
            frames: frames.filter { $0.createdAt >= since }.map(\.hex)
        )
    }

    /// Microdegrees → "43.965850" (integer math, no float rounding).
    static func sixDecimals(_ e6: Int32) -> String {
        let magnitude = abs(Int64(e6))
        let fraction = String(magnitude % 1_000_000)
        let padded = String(repeating: "0", count: 6 - fraction.count) + fraction
        return "\(e6 < 0 ? "-" : "")\(magnitude / 1_000_000).\(padded)"
    }
}
